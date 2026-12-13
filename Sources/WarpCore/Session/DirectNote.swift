// SPDX-License-Identifier: MPL-2.0

import Foundation
import GRPCCore
import NIOCore
import NIOPosix
import Synchronization
import WarpWire
#if canImport(os)
import os
#endif

/// Step timings of a `DirectNote` send, in the unified log (subsystem `com.streamx3.warptransfer`,
/// category `direct`), for diagnosing a send on a device. Never the text, an identity, an
/// address or the group code.
enum DirectTrace {
    #if canImport(os)
    private static let log = Logger(subsystem: "com.streamx3.warptransfer", category: "direct")
    #endif

    static func note(_ step: String) {
        #if canImport(os)
        log.notice("\(step, privacy: .public)")
        #endif
    }

    /// `step`, with the time left before `deadline`.
    static func note(_ step: String, before deadline: ContinuousClock.Instant) {
        let left = deadline - .now
        let ms = Int(left.components.seconds * 1000) + Int(left.components.attoseconds / 1_000_000_000_000_000)
        note("\(step) (\(ms) ms left)")
    }
}

/// One text message to one device, without a session: no listener, no DNS-SD, nothing persisted.
///
/// It is what a share sheet can do in its few seconds. A receiver keeps a message only from a
/// sender it knows: upstream from any ident it has seen since it started (src/server.py:721-735),
/// this core only from a peer it holds a channel to (`WarpSession.textReceived`). So the caller
/// sends as its app's own ConnectID, and a refusal (`DirectNoteError.refused`) means "let the
/// app send it".
///
/// The steps are those of a session's dial: the certificate from the registration port, opened
/// with the group code; one TLS channel trusting only that certificate, proved with a Ping; then
/// SendTextMessage. Only api v2 peers have a registration port to ask.
public enum DirectNote {
    public struct Target: Sendable, Equatable {
        /// An IP literal.
        public var address: String
        /// TLS service port.
        public var port: UInt16
        /// Registration (certificate) port.
        public var authPort: UInt16
        /// Only "2" is supported.
        public var apiVersion: String
        /// When set, the certificate's common name must be this host name, so an address that now
        /// belongs to another device is never used. Both upstream and this core put the host name
        /// there.
        public var hostname: String?
        /// The networks the dial may leave through (`WarpConfiguration.networkScope`): the local
        /// network only unless the user allowed more, and always with the default group code.
        public var networkScope: NetworkScope

        public init(address: String, port: UInt16, authPort: UInt16, apiVersion: String, hostname: String? = nil,
                    networkScope: NetworkScope = .local) {
            self.address = address
            self.port = port
            self.authPort = authPort
            self.apiVersion = apiVersion
            self.hostname = hostname
            self.networkScope = networkScope
        }

        /// `networkScope`, but the local network only with the default group code.
        func scope(with key: GroupKey) -> NetworkScope { key.isInsecureDefault ? .local : networkScope }
    }

    static let certificateBudget: Duration = .seconds(2)
    static let channelBudget: Duration = .seconds(2)
    /// A call with less time left than this is not started: it could only end unconfirmed.
    static let minimumCallBudget: Duration = .milliseconds(500)
    /// How long a closing client gets before its connections are cut. A connect still pending is
    /// closed at once.
    static let closeGrace: Duration = .milliseconds(500)
    /// What grpcio answers when upstream's handler returns nothing, which it does for an ident it
    /// does not know (src/server.py:724-727; grpcio 1.73.1 grpc/_server.py:678-693).
    static let upstreamUnknownSender = "Failed to serialize response!"

    /// Sends `text` as `ident`. Returns once the receiver has acknowledged it.
    ///
    /// Returns as soon as the outcome is known, and at `timeout` at the latest, even when the
    /// address never answers. Cancelling the caller counts as the timeout. Its connections and its
    /// one event loop thread are then closed in the background: closing a TLS connection waits for
    /// the peer's close_notify, up to NIOSSL's 5 s, which a sheet with seconds to live must not
    /// wait for. An answered call is the outcome whatever the closing does.
    ///
    /// `mayStartCall` is asked once, just before SendTextMessage, under the lock that decides
    /// `timedOut(mayHaveArrived:)`. False means the caller has given up: no call starts, and
    /// `send` throws `timedOut(mayHaveArrived: false)`. A caller with a deadline of its own uses
    /// it to know whether anything can have gone out.
    public static func send(_ text: String, as ident: ConnectID, hostname: String = HostName.current(),
                            to target: Target, groupCode: String, timeout: Duration = .seconds(5),
                            mayStartCall: @escaping @Sendable () -> Bool = { true }) async throws(DirectNoteError) {
        let ip = try validated(text, ident: ident, target: target)
        // Its own single thread, passed to every transport, so NIO's per-core singleton is
        // never made in a small process.
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let progress = Progress(mayStartCall: mayStartCall)
        let deadline = ContinuousClock.now + timeout
        let key = GroupKey(code: groupCode)
        let settled = Settled()
        let work = Task {
            let result = await attempt(text, as: ident, hostname: hostname, at: ip, target: target, key: key,
                                       deadline: deadline, group: group, progress: progress,
                                       settle: { settled.settle($0) })
            settled.settle(result)
        }
        let timer = Task {
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard !Task.isCancelled else { return }
            DirectTrace.note("timer: out of time")
            settled.settle(progress.expire())
            work.cancel()
        }
        let outcome = await withTaskCancellationHandler {
            await settled.value()
        } onCancel: {
            settled.settle(progress.expire())
            work.cancel()
        }
        timer.cancel()
        DirectTrace.note("settled", before: deadline)
        // The clients close themselves at the end of the attempt (cut at `closeGrace`, a TLS close
        // bounded by NIOSSL's shutdown timeout); the event loop goes once they have, so no task is
        // ever scheduled on a loop that has shut down.
        Task.detached {
            await work.value
            try? await group.shutdownGracefully()
            DirectTrace.note("closed")
        }
        if case .failure(let error) = outcome { throw error }
    }

    /// Whether `target` would take a send from `ident` as far as its certificate tells, without
    /// sending anything: the steps of `send` up to the call. It fetches the certificate from the
    /// registration port, opens it with the group code and, when `target.hostname` is set, checks
    /// that it names that host. Nothing is sent but the certificate request, no port is bound,
    /// and no TLS connection is made.
    ///
    /// A share sheet asks this before it binds its app's ports: a laptop asleep or gone, another
    /// group code, or another device at the address then settles in about two seconds with
    /// nothing held. Like `send`, it runs on one event loop thread of its own, ended in the
    /// background once its client has closed, so it leaves no thread behind.
    ///
    /// Throws `unsupportedVersion` for anything but api v2 (no I/O), `invalidRequest` for a target
    /// that cannot be dialled or an empty ident (no I/O), `wrongGroupCode`, `differentDevice`,
    /// and `unreachable` for everything else: no answer within `timeout`, a refused connection, a
    /// box that is not a certificate, or a cancelled caller. A longer `timeout` than
    /// `certificateBudget` (2 s) buys nothing: the certificate request is all there is to wait
    /// for, and the check settles at that budget at the latest.
    public static func check(as ident: ConnectID, hostname: String = HostName.current(), to target: Target,
                             groupCode: String, timeout: Duration = .seconds(2)) async throws(DirectNoteError) {
        let ip = try validated(ident: ident, target: target)
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        // Its own deadline, not only the request's: a request cut at its budget is reported only
        // after its client has shut down (`RegistrationCall.once`, up to `closeGrace` more on a
        // connection that was accepted and then said nothing), and the timer must not wait for
        // that.
        let deadline = ContinuousClock.now + min(timeout, certificateBudget)
        let key = GroupKey(code: groupCode)
        let settled = Settled()
        let work = Task {
            let result = await certificate(at: ip, target: target, hostname: hostname, key: key,
                                           deadline: deadline, group: group)
            settled.settle(result.map { _ in () })
        }
        let timer = Task {
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard !Task.isCancelled else { return }
            settled.settle(.failure(.timedOut(mayHaveArrived: false)))
            work.cancel()
        }
        let outcome = await withTaskCancellationHandler {
            await settled.value()
        } onCancel: {
            settled.settle(.failure(.timedOut(mayHaveArrived: false)))
            work.cancel()
        }
        timer.cancel()
        DirectTrace.note("check: settled", before: deadline)
        Task.detached {
            await work.value
            try? await group.shutdownGracefully()
        }
        switch outcome {
        case .success: return
        // Nothing is sent either way: for a check, no answer is the device being out of reach.
        case .failure(.timedOut): throw .unreachable("no answer in time")
        case .failure(let error): throw error
        }
    }

    /// The address to dial, or why nothing can be sent. No I/O.
    static func validated(_ text: String, ident: ConnectID, target: Target) throws(DirectNoteError) -> IPAddress {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw .invalidRequest("the message is empty")
        }
        return try validated(ident: ident, target: target)
    }

    /// `validated` without a message, for `check`.
    static func validated(ident: ConnectID, target: Target) throws(DirectNoteError) -> IPAddress {
        guard !ident.rawValue.isEmpty else { throw .invalidRequest("no identity to send as") }
        // A v1 peer has no registration port; its certificate comes over UDP.
        guard target.apiVersion == "2", target.authPort != 0 else { throw .unsupportedVersion(target.apiVersion) }
        guard let ip = IPAddress(target.address), target.port != 0 else {
            throw .invalidRequest("not a usable address")
        }
        return ip
    }

    /// The certificate at `ip`, opened with `key`, and checked to name `target.hostname` when that
    /// is set. Its client is shut down before it returns. Shared by `send` and `check`.
    private static func certificate(at ip: IPAddress, target: Target, hostname: String, key: GroupKey,
                                    deadline: ContinuousClock.Instant,
                                    group: any EventLoopGroup) async -> Result<String, DirectNoteError> {
        let pem: String
        do {
            let remaining = deadline - .now
            guard remaining > .zero else { return .failure(.timedOut(mayHaveArrived: false)) }
            let query = CertificateRequest.query(asking: ip, hostname: hostname)
            let budget = min(certificateBudget, remaining)
            DirectTrace.note("certificate: asking", before: deadline)
            let sealed = try await RegistrationCall.once(ip, port: target.authPort, scope: target.scope(with: key),
                                                         on: group, grace: closeGrace) {
                try await $0.requestCertificate(query, options: .timeout(budget)).box
            }
            DirectTrace.note("certificate: answered, client closed", before: deadline)
            pem = try CertificateRequest.open(sealed, key: key)
        } catch let error as CertificateFetchError {
            return .failure(error == .wrongGroupCode ? .wrongGroupCode : .unreachable("no usable certificate"))
        } catch {
            return .failure(beforeCall(error))
        }

        if let expected = target.hostname?.trimmingCharacters(in: .whitespacesAndNewlines), !expected.isEmpty {
            let found = CertificateRequest.commonName(ofPEM: pem) ?? ""
            guard found.caseInsensitiveCompare(expected) == .orderedSame else {
                return .failure(.differentDevice(found: WarpSession.bounded(found)))
            }
        }
        return .success(pem)
    }

    /// Certificate, channel, call. Every client it makes is shut down before it returns; the
    /// call's outcome goes to `settle` before the channel is closed.
    private static func attempt(_ text: String, as ident: ConnectID, hostname: String, at ip: IPAddress,
                                target: Target, key: GroupKey, deadline: ContinuousClock.Instant,
                                group: any EventLoopGroup, progress: Progress,
                                settle: @Sendable (Result<Void, DirectNoteError>) -> Void) async -> Result<Void, DirectNoteError> {
        let pem: String
        switch await certificate(at: ip, target: target, hostname: hostname, key: key, deadline: deadline, group: group) {
        case .success(let found): pem = found
        case .failure(let error): return .failure(error)
        }

        let link: PeerLink
        do {
            link = try PeerLink(address: ip, port: target.port, certificatePEM: pem, scope: target.scope(with: key),
                                eventLoopGroup: group, channels: ClientChannels())
        } catch {
            return .failure(.unreachable(describe(error)))
        }
        let result = await converse(link, text: text, as: ident, hostname: hostname, deadline: deadline,
                                    progress: progress)
        settle(result)
        DirectTrace.note("link: closing", before: deadline)
        await link.shutdown(grace: closeGrace)
        DirectTrace.note("link: closed", before: deadline)
        return result
    }

    private static func converse(_ link: PeerLink, text: String, as ident: ConnectID, hostname: String,
                                 deadline: ContinuousClock.Instant, progress: Progress) async -> Result<Void, DirectNoteError> {
        var caller = WireCaller()
        caller.ident = ident.rawValue
        caller.hostname = hostname
        do {
            let remaining = deadline - .now
            guard remaining > .zero else { return .failure(.timedOut(mayHaveArrived: false)) }
            try await link.prove(as: caller, timeout: min(channelBudget, remaining))
            DirectTrace.note("link: proved", before: deadline)
        } catch {
            DirectTrace.note("link: not proved", before: deadline)
            return .failure(beforeCall(error))
        }
        let remaining = deadline - .now
        guard remaining >= minimumCallBudget, progress.enterCall() else {
            return .failure(.timedOut(mayHaveArrived: false))
        }
        var note = WireNote()
        note.ident = ident.rawValue
        note.sentAt = WarpSession.uptimeKey()   // receivers ignore it
        note.text = text
        do {
            _ = try await link.warp.sendTextMessage(note, options: .timeout(remaining))
            progress.answered()
            DirectTrace.note("call: answered", before: deadline)
            return .success(())
        } catch {
            let failure = callFailure(error)
            DirectTrace.note("call: failed, may have arrived: \(failure.mayHaveArrived)", before: deadline)
            return .failure(failure)
        }
    }

    /// A failure before SendTextMessage started: nothing can have arrived.
    static func beforeCall(_ error: any Error) -> DirectNoteError {
        if error is CancellationError { return .timedOut(mayHaveArrived: false) }
        if let e = error as? RPCError, e.code == .deadlineExceeded || e.code == .cancelled {
            return .timedOut(mayHaveArrived: false)
        }
        return .unreachable(describe(error))
    }

    /// A failure of SendTextMessage itself. Only an answer from the receiver's handler proves
    /// that it kept nothing; anything else may have arrived.
    static func callFailure(_ error: any Error) -> DirectNoteError {
        if error is CancellationError { return .timedOut(mayHaveArrived: true) }
        guard let e = error as? RPCError else { return .notConfirmed(describe(error)) }
        switch e.code {
        // This core's receivers (`WarpSession.textReceived`).
        case .notFound:
            return .refused(.unknownSender)
        case .failedPrecondition:
            return .refused(.notConnected)
        // This core's receivers that take nothing (`WarpConfiguration.acceptsIncoming`): a share
        // sheet's session, refusing before it looks at the note.
        case .unavailable where e.message == WarpSession.notReceiving:
            return .refused(.other(WarpSession.bounded(describe(e))))
        // Upstream, for an ident it does not know. Any other INTERNAL may come after the note
        // was stored.
        case .internalError where e.message == upstreamUnknownSender:
            return .refused(.unknownSender)
        case .permissionDenied, .unauthenticated, .unimplemented:
            return .refused(.other(WarpSession.bounded(describe(e))))
        case .deadlineExceeded, .cancelled:
            return .timedOut(mayHaveArrived: true)
        default:
            return .notConfirmed(WarpSession.bounded(describe(e)))
        }
    }

    /// Whether SendTextMessage has started. The deadline and the call race for it, so a call
    /// never starts after the deadline has been reported as "nothing sent".
    private final class Progress: Sendable {
        private enum Stage { case dialing, calling, answered, expired }
        private let stage = Mutex(Stage.dialing)
        private let mayStartCall: @Sendable () -> Bool

        init(mayStartCall: @escaping @Sendable () -> Bool) {
            self.mayStartCall = mayStartCall
        }

        /// False once the deadline has passed, or if the caller has given up. Asks the caller
        /// under this lock, so the two agree on whether the call started.
        func enterCall() -> Bool {
            stage.withLock { stage in
                guard stage == .dialing, mayStartCall() else { return false }
                stage = .calling
                return true
            }
        }

        /// The receiver acknowledged the call: that is the outcome, whatever comes after.
        func answered() {
            stage.withLock { stage in
                if stage == .calling { stage = .answered }
            }
        }

        /// Out of time, or the caller gave up: the outcome that stands. Sent if the call was
        /// answered, "may have arrived" if it had started.
        func expire() -> Result<Void, DirectNoteError> {
            stage.withLock { stage in
                switch stage {
                case .answered:
                    return .success(())
                case .calling:
                    stage = .expired
                    return .failure(.timedOut(mayHaveArrived: true))
                case .dialing, .expired:
                    stage = .expired
                    return .failure(.timedOut(mayHaveArrived: false))
                }
            }
        }
    }

    /// The first outcome wins; `value` waits for it.
    private final class Settled: Sendable {
        private struct State {
            var result: Result<Void, DirectNoteError>?
            var waiter: CheckedContinuation<Result<Void, DirectNoteError>, Never>?
        }

        private let state = Mutex(State())

        func settle(_ result: Result<Void, DirectNoteError>) {
            let waiter = state.withLock { state -> CheckedContinuation<Result<Void, DirectNoteError>, Never>? in
                guard state.result == nil else { return nil }
                state.result = result
                defer { state.waiter = nil }
                return state.waiter
            }
            waiter?.resume(returning: result)
        }

        func value() async -> Result<Void, DirectNoteError> {
            await withCheckedContinuation { continuation in
                let ready = state.withLock { state -> Result<Void, DirectNoteError>? in
                    if let result = state.result { return result }
                    state.waiter = continuation
                    return nil
                }
                if let ready { continuation.resume(returning: ready) }
            }
        }
    }
}

public enum DirectNoteError: Error, Sendable, Equatable, LocalizedError {
    public enum Refusal: Sendable, Equatable {
        /// The receiver does not know the sender's ident.
        case unknownSender
        /// The receiver knows the sender but holds no channel to it (this core's receivers).
        case notConnected
        case other(String)
    }

    /// Nothing was sent: a blank message, no ident, or an address that cannot be dialled.
    case invalidRequest(String)
    /// The device does not speak api v2. Nothing was sent, and nothing was dialled.
    case unsupportedVersion(String)
    /// The certificate request, the connection or the TLS check failed. Nothing was sent.
    case unreachable(String)
    /// The certificate did not open with the group code. Nothing was sent.
    case wrongGroupCode
    /// The certificate names another host than the target's. Nothing was sent.
    case differentDevice(found: String)
    /// The receiver answered and kept nothing.
    case refused(Refusal)
    /// Out of time. The message may have arrived only if the call had started.
    case timedOut(mayHaveArrived: Bool)
    /// The call went out and failed: the message may have arrived.
    case notConfirmed(String)

    /// Whether the receiver may have kept the message. If not, sending it again cannot duplicate it.
    public var mayHaveArrived: Bool {
        switch self {
        case .notConfirmed: true
        case .timedOut(let started): started
        default: false
        }
    }

    public var errorDescription: String? {
        switch self {
        case .invalidRequest(let why): "Nothing was sent: \(why)."
        case .unsupportedVersion(let version):
            "The device speaks protocol version \(TerminalText.sanitized(version)); direct messages need version 2."
        case .unreachable(let why): "Could not reach the device: \(TerminalText.sanitized(why))"
        case .wrongGroupCode: "The device uses a different group code."
        case .differentDevice(let found):
            "Another device (\(TerminalText.sanitized(found))) now answers at that address."
        case .refused(.unknownSender): "The device does not know this one yet."
        case .refused(.notConnected): "The device is not connected to this one."
        case .refused(.other(let why)): "The device refused the message: \(TerminalText.sanitized(why))"
        case .timedOut(false): "The device did not answer in time. Nothing was sent."
        case .timedOut(true): "The device did not answer in time. The message may have arrived."
        case .notConfirmed(let why): "Not confirmed; the message may have arrived (\(TerminalText.sanitized(why)))."
        }
    }
}
