// SPDX-License-Identifier: MPL-2.0

import Dispatch
import Foundation
import NIOCore
import NIOSSL
import Synchronization

/// What `WarpSession.abortNow()` reaches from any thread, without the actor: a latch, the
/// connections of the servers running now (their listeners among them), and every TCP channel the
/// session's clients make.
///
/// The share sheet's session holds its app's two ports, and iOS may freeze or kill the sheet
/// right after its expiry handler returns. A frozen process that still listens keeps the app from
/// binding, and one whose StartTransfer streams still run goes on feeding the receiver; a
/// graceful stop is asynchronous and waits on the actor, which may be busy. So the handler cuts
/// everything synchronously here, and the actor cleans up after it when it can.
final class Termination: Sendable {
    private struct State {
        var terminated = false
        var servers: [ObjectIdentifier: ServerConnections] = [:]
    }

    private let state = Mutex(State())

    /// Every TCP channel of the session's clients: its links to peers and its registration calls
    /// (`PeerLink`, `RegistrationCall.with`). Once `terminate` has closed it, a client that tries
    /// to connect again fails before any SYN leaves.
    let clients = ClientChannels()

    /// Set for good by `terminate`. Every path that would dial, register, retry or start checks it.
    var isTerminated: Bool { state.withLock { $0.terminated } }

    /// A server about to bind. False once terminated: it must not start. A server adopted just
    /// before `terminate` is closed by it, and its bind then fails (`ServerConnections.listening`).
    func adopt(_ connections: ServerConnections) -> Bool {
        state.withLock { state in
            guard !state.terminated else { return false }
            state.servers[ObjectIdentifier(connections)] = connections
            return true
        }
    }

    /// A server that has stopped.
    func release(_ connections: ServerConnections) {
        _ = state.withLock { $0.servers.removeValue(forKey: ObjectIdentifier(connections)) }
    }

    /// Sets the latch, closes every client channel, every listener and every accepted connection
    /// (`Channel.closeNow`), and waits until they have all closed, at most `limit`. Waits for no
    /// channel of the calling thread's own event loop, which could not close while it waits.
    /// Idempotent.
    func terminate(waitingAtMost limit: Duration) {
        let servers = state.withLock { state in
            state.terminated = true
            return Array(state.servers.values)
        }
        let closing = clients.closeAllNow() + servers.flatMap { $0.closeEverything() }
        let closed = DispatchGroup()
        for channel in closing where !channel.eventLoop.inEventLoop {
            closed.enter()
            channel.closeFuture.whenComplete { _ in closed.leave() }
        }
        let (seconds, attoseconds) = limit.components
        let nanoseconds = Int(seconds) * 1_000_000_000 + Int(attoseconds / 1_000_000_000)
        _ = closed.wait(timeout: .now() + .nanoseconds(max(0, nanoseconds)))
    }
}

extension Channel {
    /// Closes the connection at once, from any thread, for an abort: the peer gets a reset, and
    /// the socket is gone as soon as the channel's event loop gets to it.
    ///
    /// A plain `close()` is not enough on a TLS connection. NIOSSL turns it into a close_notify,
    /// then keeps the socket open until the peer answers with its own or its shutdown timeout
    /// passes (5 s; NIOSSLHandler `closeAll`). grpc-core never answers one, nor does a laptop
    /// asleep or a receiver whose window is full; and a process frozen meanwhile never runs that
    /// timeout, so the peer would hold a connection to it until its keepalive gave up. So the
    /// close starts below the TLS handler, at the socket, with SO_LINGER 0: no close_notify, and
    /// a reset rather than a FIN that would wait behind whatever the kernel still has to send.
    func closeNow() {
        eventLoop.execute {
            if let socket = self as? any SocketOptionProvider {
                _ = socket.setSoLinger(linger(l_onoff: 1, l_linger: 0))
            }
            if let tls = try? self.pipeline.syncOperations.context(handlerType: NIOSSLHandler.self) {
                tls.close(promise: nil)
            } else {
                self.close(promise: nil)
            }
        }
    }
}
