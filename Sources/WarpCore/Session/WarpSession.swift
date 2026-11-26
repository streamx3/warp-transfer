// SPDX-License-Identifier: MPL-2.0

import Foundation

/// The whole protocol engine behind one object: servers, discovery, peer connections and
/// transfers. Apps and the CLI drive it through these methods and observe `events`.
///
/// `events` is single-consumer: iterate it from exactly one task.
public actor WarpSession {
    public nonisolated let events: AsyncStream<WarpEvent>
    public nonisolated let connectID: ConnectID
    let eventSink: AsyncStream<WarpEvent>.Continuation
    var configuration: WarpConfiguration
    let store: WarpStateStore

    public init(configuration: WarpConfiguration, store: WarpStateStore = DefaultsStateStore()) {
        var sink: AsyncStream<WarpEvent>.Continuation!
        events = AsyncStream(bufferingPolicy: .unbounded) { sink = $0 }
        eventSink = sink
        self.configuration = configuration
        self.store = store
        if let saved = store.loadConnectID() {
            connectID = saved
        } else {
            let fresh = ConnectID.generate(hostname: configuration.hostname)
            store.saveConnectID(fresh)
            connectID = fresh
        }
    }

    /// Starts both servers and discovery. Safe to call again after `stop()`.
    public func start() async {}

    /// Stops everything. Active transfers fail.
    public func stop() async {}

    /// Mobile lifecycle: withdraw from the network but keep transfer records.
    public func suspend() async {}

    /// Mobile lifecycle: come back after `suspend()`.
    public func resume() async {}

    /// Applies new settings; restarts the servers when ports, group code or name change.
    public func update(configuration: WarpConfiguration) async {}

    public func currentConfiguration() -> WarpConfiguration { configuration }

    public func peers() -> [PeerSnapshot] { [] }

    public func transfers() -> [TransferSnapshot] { [] }

    /// Offers files and folders to a connected peer. Returns once the offer is delivered.
    @discardableResult
    public func send(_ urls: [URL], to peer: ConnectID) async throws -> TransferID {
        throw WarpError.notRunning
    }

    public func sendText(_ text: String, to peer: ConnectID) async throws {
        throw WarpError.notRunning
    }

    /// Accepts an incoming offer and starts pulling the data.
    public func accept(_ id: TransferID) async {}

    /// Declines an incoming offer.
    public func decline(_ id: TransferID) async {}

    /// Withdraws an outgoing offer, or stops a running transfer in either direction.
    public func cancel(_ id: TransferID) async {}

    /// Re-offers a failed or stopped outgoing transfer under the same key.
    public func retry(_ id: TransferID) async throws {}

    /// Forgets a finished transfer.
    public func remove(_ id: TransferID) {}

    /// Forgets every transfer that is no longer active.
    public func clearFinished() {}

    /// Adds a peer by address, for networks where discovery does not reach.
    /// Accepts "ip", "ip:authPort", "[v6]:authPort" or a "warpinator://" URL.
    public func connect(toAddress address: String) async throws {}

    /// Drops and re-establishes the connection to a peer.
    public func reconnect(_ peer: ConnectID) async {}
}
