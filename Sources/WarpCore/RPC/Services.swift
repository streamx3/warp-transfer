// SPDX-License-Identifier: MPL-2.0

import Foundation
import GRPCCore
import WarpWire

/// The TLS peer service. Every handler identifies the caller by the ident it claims; deployed
/// peers authenticate nothing more (no client certificates), so neither can we without
/// breaking interop. Unknown idents get NOT_FOUND.
struct WarpService: WireWarp.SimpleServiceProtocol {
    let session: WarpSession

    func checkDuplexConnection(request: WireCaller, context: ServerContext) async throws -> WireDuplexState {
        await session.peerAskedForDuplex(request.ident, remote: context.remotePeer)
        var reply = WireDuplexState()
        reply.ready = await session.hasChannel(to: request.ident)
        return reply
    }

    func waitingForDuplex(request: WireCaller, context: ServerContext) async throws -> WireDuplexState {
        await session.peerAskedForDuplex(request.ident, remote: context.remotePeer)
        // Same budget deployed peers use: 20 checks a quarter second apart.
        for i in 0..<20 {
            if await session.hasChannel(to: request.ident) {
                var reply = WireDuplexState()
                reply.ready = true
                return reply
            }
            if i < 19 { try await Task.sleep(for: .milliseconds(250)) }
        }
        throw RPCError(code: .deadlineExceeded, message: "no channel back to the caller yet")
    }

    func getRemoteMachineInfo(request: WireCaller, context: ServerContext) async throws -> WirePeerInfo {
        await session.localPeerInfo()
    }

    func getRemoteMachineAvatar(request: WireCaller, response: RPCWriter<WireAvatarPiece>, context: ServerContext) async throws {
        throw RPCError(code: .notFound, message: "no avatar")
    }

    func processTransferOpRequest(request: WireOffer, context: ServerContext) async throws -> WireNothing {
        let hold = await session.beforeOffer
        await hold()
        try await session.offerReceived(request)
        return WireNothing()
    }

    func pauseTransferOp(request: WireOpRef, context: ServerContext) async throws -> WireNothing {
        throw RPCError(code: .unimplemented, message: "pausing is not supported")
    }

    func sendTextMessage(request: WireNote, context: ServerContext) async throws -> WireNothing {
        try await session.textReceived(request)
        return WireNothing()
    }

    func startTransfer(request: WireOpRef, response: RPCWriter<WirePiece>, context: ServerContext) async throws {
        let job = try await session.beginSending(request)
        var sent: UInt64 = 0
        // The piece about to go out, before compression (zero for folders and links).
        var payload = 0
        var lastReport = ContinuousClock.now
        // False when a stop ended the run before its last piece: the stream is incomplete.
        let complete: Bool
        do {
            complete = try await PieceSource(plan: job.plan, blockSize: job.blockSize, compress: job.compress).run(
                isCancelled: { job.stop.isSet },
                progress: {
                    sent += UInt64($0)
                    payload = $0
                },
                emit: { piece in
                    job.delivery?.willWrite(payload: payload)
                    payload = 0
                    try await response.write(piece)
                    try await job.afterPiece()
                    if ContinuousClock.now - lastReport > .milliseconds(250) {
                        lastReport = .now
                        await session.sendProgress(job.id, bytes: sent)
                    }
                })
        } catch {
            await session.sendEnded(job.id, bytes: sent, error: error)
            if WarpSession.isCancellation(error) { throw error }
            // Deployed senders end the stream "successfully" on a read error, leaving the
            // receiver to notice missing items. Failing the call is more honest, and every
            // receiver treats it as a failed transfer.
            throw RPCError(code: .aborted, message: "sender failed: \(describe(error))")
        }
        // Every piece is handed to gRPC, not yet delivered: the trailers follow once this returns
        // (for a grpc-core receiver, once its app has read every piece), and the session reports
        // the transfer finished only when the receiver has it all.
        guard await session.sendWritten(job, bytes: sent, complete: complete),
              await job.delivery?.trailersReleased() ?? true else {
            // Stopped: say so in-band. Ending with OK would let the receiver keep a truncated file.
            throw RPCError(code: .cancelled, message: "stopped by sender")
        }
    }

    func cancelTransferOpRequest(request: WireOpRef, context: ServerContext) async throws -> WireNothing {
        guard await session.isKnownPeer(request.ident) else { throw RPCError(code: .notFound, message: "unknown sender") }
        await session.remoteCancelled(request)
        return WireNothing()
    }

    func stopTransfer(request: WireHalt, context: ServerContext) async throws -> WireNothing {
        guard await session.isKnownPeer(request.op.ident) else { throw RPCError(code: .notFound, message: "unknown sender") }
        await session.remoteStopped(request)
        return WireNothing()
    }

    func ping(request: WireCaller, context: ServerContext) async throws -> WireNothing {
        WireNothing()
    }
}

/// The plaintext bootstrap service.
struct RegistrationService: WireWarpRegistration.SimpleServiceProtocol {
    let session: WarpSession

    func requestCertificate(request: WireCertQuery, context: ServerContext) async throws -> WireSealedCert {
        guard let sealed = await session.sealedCertificate() else {
            throw RPCError(code: .unavailable, message: "starting up")
        }
        var reply = WireSealedCert()
        reply.box = sealed
        return reply
    }

    func registerService(request: WirePresence, context: ServerContext) async throws -> WirePresence {
        await session.manualRegistration(request, remote: context.remotePeer)
    }
}
