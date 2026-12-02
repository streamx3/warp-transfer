// SPDX-License-Identifier: MPL-2.0

import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import Network
import WarpWire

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

    // Running state
    var status: ServiceStatus = .stopped
    var groupKey: GroupKey
    var identity: LocalIdentity?
    var localAddresses: [LocalAddress] = []
    var servers: [any ServerHandle] = []
    /// The TLS server's connections and StartTransfer streams, while it runs.
    var warpConnections: ServerConnections?
    var discovery: DNSSDDiscovery?
    var discoveryTask: Task<Void, Never>?
    var pathMonitor: NWPathMonitor?
    var pathDebounce: Task<Void, Never>?
    var suspended = false
    /// Whether `resume()` restarts the service: set by `suspend()` when it stopped a running one.
    var resumeStarts = false
    /// The latest `start()` or `stop()` called; each runs once the one before it has ended
    /// (`inTurn`).
    private var lifecycle: Task<Void, Never>?
    /// Set while `stop()` runs, which can take seconds (`drainDeliveries`): no new sends or
    /// offers are taken, which nothing would end.
    var stopping = false
    var announceVariant = false
    /// When our real (post-flush) DNS-SD record went out; nil while the flush dance runs.
    var announcedAt: Date?

    // Peers and transfers
    var peerTable: [ConnectID: PeerRecord] = [:]
    var transferTable: [TransferID: TransferRecord] = [:]
    var notes: [TextNote] = []
    var lastOpKey: UInt64 = 0
    /// The last generation handed to a peer's connection attempt (`nextGeneration`).
    var lastGeneration = 0
    /// Measures the space left for the download folder (`FreeSpace.available`). Tests replace it
    /// to pin what the volume reports.
    var freeSpace: @Sendable (URL) -> UInt64? = { FreeSpace.available(at: $0) }
    /// Awaited by every receive job just before the writer's `finish()`, which no stop can
    /// interrupt and whose length a peer can stretch (with many links, say). Does nothing; tests
    /// replace it to hold a job there.
    var beforeFinish: @Sendable () async -> Void = {}
    /// Awaited by every receive job after each piece it writes, and by every send after each
    /// piece it hands to gRPC. Does nothing; tests replace it to slow or hold a receiver so that
    /// sent data piles up in flight, or a sender so that it is still writing when stopped.
    var afterPiece: @Sendable () async throws -> Void = {}
    /// Tests: every send ignores its stream's back-pressure (`Delivery.hideBackPressure`).
    var ignoresBackPressure = false
    /// How long `stop()` lets sends whose every piece is written finish delivering. Several
    /// seconds of LAN throughput, enough for what gRPC and the socket typically still hold when
    /// a sender is not held back by its receiver; within the time iOS leaves the app after its
    /// background grace; short enough that a stuck receiver cannot hold a stop for long.
    var drainTimeout: Duration = .seconds(5)
    /// How long a delivery may see no progress on its connection before it fails (`Delivery`).
    /// Twice the keepalive's 15 s, which ends a peer that is gone; this ends one that is stuck.
    var stallLimit: Duration = .seconds(30)
    /// How long `stop()` stays connected after a send was delivered (`lastDelivery`). Delivered
    /// means the receiver's TCP stack has every byte, not that its app has read them: upstream's
    /// gRPC can hold far more than a stream window unread, and our GOAWAY makes it cancel the
    /// call and delete the file. Two seconds is a heuristic, and measured too short for many tiny
    /// files (2026-12-02, upstream 2.0.4 on a laptop: 2,000 files of up to 8 KiB finished 0.5 s
    /// before the GOAWAY; of 5,000 files of up to 1.5 KiB, 1,947 were written when it came and
    /// the folder was deleted). A settle derived from what was sent replaces it (vault §18.10).
    var deliverySettle: Duration = .seconds(2)
    /// When a send was last reported finished (`deliveryEnded`).
    var lastDelivery: ContinuousClock.Instant?

    public init(configuration: WarpConfiguration, store: WarpStateStore = DefaultsStateStore()) {
        var sink: AsyncStream<WarpEvent>.Continuation!
        events = AsyncStream(bufferingPolicy: .unbounded) { sink = $0 }
        eventSink = sink
        self.configuration = configuration
        self.store = store
        groupKey = GroupKey(code: configuration.groupCode)
        if let saved = store.loadConnectID() {
            connectID = saved
        } else {
            let fresh = ConnectID.generate(hostname: configuration.hostname)
            store.saveConnectID(fresh)
            connectID = fresh
        }
    }

    func emit(_ event: WarpEvent) { eventSink.yield(event) }
    func log(_ line: String) { eventSink.yield(.log(line)) }

    // MARK: Lifecycle

    /// Starts both servers and discovery. Safe to call again after `stop()`.
    public func start() async { await inTurn { await $0.startNow() } }

    /// Runs `step` once every `start()` and `stop()` called before it has ended. A stop can take
    /// seconds (`drainDeliveries`), and a start or second stop beside it would take the servers
    /// from under it or bring them up while it still stops.
    private func inTurn(_ step: @escaping @Sendable (isolated WarpSession) async -> Void) async {
        let previous = lifecycle
        let mine = Task { await previous?.value; await step(self) }
        lifecycle = mine
        await mine.value
    }

    private func startNow() async {
        switch status {
        case .running, .starting: return
        default: break
        }
        setStatus(.starting)
        groupKey = GroupKey(code: configuration.groupCode)
        if groupKey.isInsecureDefault {
            log("Using the default group code: the network is not protected and auto-accept is off.")
        }
        do {
            try await startServers()
        } catch {
            await stopServers()
            setStatus(.failed(describe(error)))
            return
        }
        setStatus(.running(addresses: localAddresses.map { $0.address.description }))
        if configuration.useDiscovery { startDiscovery() }
        startPathMonitor()
        // Peers known from before (manual ones, or a restart) reconnect with the new identity.
        for id in peerTable.keys { restartConnection(id) }
    }

    /// Stops everything. Active transfers fail, except sends whose every piece is written: those
    /// get `drainTimeout` to reach their receiver first, and its app `deliverySettle` to read
    /// what it got.
    public func stop() async { await inTurn { await $0.stopNow() } }

    private func stopNow() async {
        stopping = true
        defer { stopping = false }
        pathMonitor?.cancel(); pathMonitor = nil
        pathDebounce?.cancel(); pathDebounce = nil
        stopDiscovery()
        // Before the channels go, which would fail waiting offers as "Connection lost".
        failActiveTransfers(reason: "Stopped")
        // Before the servers' GOAWAY: upstream closes its whole channel when it gets one, which
        // cancels a receive still running on it.
        await drainDeliveries()
        await settleDeliveries()
        // Again, with no wait before the links go: an offer already on its way when the stop
        // began can have reached a peer meanwhile.
        failActiveTransfers(reason: "Stopped")
        for id in peerTable.keys { dropConnection(id, reason: nil) }
        await stopServers()
        identity = nil
        setStatus(.stopped)
    }

    /// Waits for every send's delivery (`TransferRecord.delivery`), cancelling those still
    /// running at `drainTimeout`, which resets their streams and fails them.
    private func drainDeliveries() async {
        let deadline = ContinuousClock.now + drainTimeout
        var awaited = Set<Task<Void, Never>>()
        // Again until none is left: a handler that finished writing meanwhile adds one. Each
        // task once: a record left holding an ended one must not keep this looping.
        while case let pending = transferTable.values
            .filter({ $0.snapshot.state == .transferring }).compactMap(\.delivery)
            .filter({ !awaited.contains($0) }), !pending.isEmpty {
            let cutoff = Task {
                guard (try? await Task.sleep(until: deadline)) != nil else { return }
                for task in pending { task.cancel() }
            }
            for task in pending { await task.value }
            cutoff.cancel()
            awaited.formUnion(pending)
        }
    }

    /// Stays up until `deliverySettle` has passed since the last delivery.
    private func settleDeliveries() async {
        guard let last = lastDelivery, ContinuousClock.now < last + deliverySettle else { return }
        try? await Task.sleep(until: last + deliverySettle, clock: .continuous)
    }

    /// Mobile lifecycle: withdraw from the network but keep transfer records.
    public func suspend() async {
        guard !suspended else { return }
        suspended = true
        if case .stopped = status {
            resumeStarts = false
            return
        }
        resumeStarts = true
        await stop()
    }

    /// Mobile lifecycle: come back after `suspend()`. Starts the service again only if `suspend()`
    /// stopped a running one: a session the caller never started (an app still waiting for its
    /// group code, say) must not go on the network with whatever configuration it was created with.
    public func resume() async {
        guard suspended else { return }
        suspended = false
        if resumeStarts { await start() }
    }

    /// Applies new settings; restarts the servers when anything on the wire changes.
    public func update(configuration new: WarpConfiguration) async {
        let old = configuration
        configuration = new
        let needsRestart = old.groupCode != new.groupCode || old.port != new.port || old.authPort != new.authPort
            || old.hostname != new.hostname || old.deviceKind != new.deviceKind || old.useDiscovery != new.useDiscovery
            || old.addressOverride != new.addressOverride || old.bindAddress != new.bindAddress
        if needsRestart, case .running = status {
            await stop()
            // Suspended meanwhile: resume() starts it.
            if suspended { resumeStarts = true; return }
            await start()
        }
    }

    public func currentConfiguration() -> WarpConfiguration { configuration }

    public func peers() -> [PeerSnapshot] { peerTable.values.map(\.snapshot).sorted { $0.title < $1.title } }

    public func transfers() -> [TransferSnapshot] { transferTable.values.map(\.snapshot).sorted { $0.startedAt < $1.startedAt } }

    public func textNotes() -> [TextNote] { notes }

    /// True while anything is being offered or transferred (e.g. to ask iOS for background time),
    /// including a stopped transfer whose last steps are still running (`TransferRecord.task`).
    public func hasActiveTransfers() -> Bool { transferTable.values.contains { $0.isBusy } }

    func setStatus(_ s: ServiceStatus) {
        status = s
        emit(.status(s))
    }

    // MARK: Servers

    private func startServers() async throws {
        localAddresses = configuration.addressOverride.map { list in
            list.map { LocalAddress(interface: "override", address: $0, prefixLength: $0.isV4 ? 24 : 64) }
        } ?? NetworkInterfaces.usableAddresses()
        let hostname = configuration.hostname
        let addresses = localAddresses.map(\.address)
        let id = try await Task.detached { try LocalIdentity.generate(hostname: hostname, addresses: addresses) }.value
        identity = id
        announceVariant = store.nextAnnouncementVariant()

        let bind = configuration.bindAddress ?? "0.0.0.0"
        let bindIsV6 = bind.contains(":")
        func address(_ port: UInt16) -> GRPCNIOTransportCore.SocketAddress {
            bindIsV6 ? .ipv6(host: bind, port: Int(port)) : .ipv4(host: bind, port: Int(port))
        }

        let warpConnections = ServerConnections()
        let warpTransport = PosixServer(
            address: address(configuration.port),
            transportSecurity: .tls(
                certificateChain: [.bytes(Array(id.certificatePEM.utf8), format: .pem)],
                privateKey: .bytes(Array(id.privateKeyPEM.utf8), format: .pem)),
            config: .defaults {
                $0.connection.keepalive = Keepalive.server
                warpConnections.install(in: &$0)
            })
        let warp = RunningServer(transport: warpTransport, services: [WarpService(session: self)],
                                 connections: warpConnections)
        servers.append(warp)
        self.warpConnections = warpConnections

        let regConnections = ServerConnections()
        let regTransport = PosixServer(address: address(configuration.authPort), transportSecurity: .plaintext,
                                       config: .defaults { regConnections.install(in: &$0) })
        let reg = RunningServer(transport: regTransport, services: [RegistrationService(session: self)],
                                connections: regConnections)
        servers.append(reg)

        let boundWarp = try await warp.bound()
        let boundReg = try await reg.bound()
        log("Listening: TLS \(boundWarp), registration \(boundReg); certificate covers \(addresses.map(\.description).joined(separator: ", "))")
    }

    private func stopServers() async {
        let running = servers
        servers = []
        warpConnections = nil
        for s in running { s.shutdown() }
        for s in running { await s.finished() }
    }

    /// The certificate sealed with the group key, for RequestCertificate.
    func sealedCertificate() -> String? {
        identity?.sealedCertificate(for: groupKey)
    }

    // MARK: Discovery

    private func startDiscovery() {
        announcedAt = nil
        let d = DNSSDDiscovery()
        discovery = d
        let hostname = configuration.hostname
        log(configuration.deviceKind.map { "Announcing \(hostname) as \($0.label)" }
            ?? "Announcing \(hostname) (device type unknown)")
        d.advertise(.init(ident: connectID, hostname: hostname, port: configuration.port,
                          authPort: configuration.authPort, alternateKeyOrder: announceVariant,
                          flushDelay: configuration.flushDelay, deviceKind: configuration.deviceKind))
        d.startBrowsing()
        discoveryTask = Task { [weak self] in
            for await event in d.events {
                guard let self else { return }
                await self.handleDiscovery(event)
            }
        }
    }

    private func stopDiscovery() {
        discovery?.stopAdvertising()
        discovery?.stopBrowsing()
        discovery = nil
        discoveryTask?.cancel()
        discoveryTask = nil
    }

    private func handleDiscovery(_ event: DiscoveryEvent) {
        switch event {
        case .updated(let service):
            discovered(service)
        case .removed(let ident):
            lostFromDiscovery(ident)
        case .advertised(let ident):
            announcedAt = Date()
            log("Announced as \(ident)")
        case .nameConflict:
            log("Another device announces our identifier; this installation needs a new one. Restart to apply.")
            store.saveConnectID(ConnectID.generate(hostname: configuration.hostname))
        case .failed(let code, let what):
            // -65570 is kDNSServiceErr_PolicyDenied: local network access refused.
            if code == -65570 {
                log("Local network access was denied; allow it in Settings > Privacy > Local Network.")
                setStatus(.localNetworkDenied)
            } else {
                log("DNS-SD \(what) failed: \(code)")
            }
        }
    }

    // MARK: Network changes

    private func startPathMonitor() {
        let monitor = NWPathMonitor()
        pathMonitor = monitor
        monitor.pathUpdateHandler = { [weak self] _ in
            guard let self else { return }
            Task { await self.networkChanged() }
        }
        monitor.start(queue: DispatchQueue(label: "warpcore.path"))
    }

    /// Addresses changed: the certificate must name the new ones, so restart (debounced).
    private func networkChanged() {
        guard configuration.addressOverride == nil, case .running = status else { return }
        pathDebounce?.cancel()
        pathDebounce = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            await self.restartIfAddressesChanged()
        }
    }

    private func restartIfAddressesChanged() async {
        let now = Set(NetworkInterfaces.usableAddresses().map(\.address))
        guard now != Set(localAddresses.map(\.address)) else { return }
        log("Network addresses changed; restarting with a new certificate.")
        await stop()
        // Suspended meanwhile (this runs outside the app's own ordering): resume() starts it.
        if suspended { resumeStarts = true; return }
        await start()
    }

    // MARK: Helpers

    /// Operation keys only need to be unique per sender; microseconds of uptime, forced
    /// strictly increasing, match what deployed peers use.
    func nextOpKey() -> UInt64 {
        lastOpKey = max(lastOpKey + 1, Self.uptimeKey())
        return lastOpKey
    }

    /// Takes `key`, handed out by an earlier run in this boot (`SendOptions.reuseKey`), so that
    /// `nextOpKey` never hands it out again. False for a key ahead of both the clock and every
    /// key handed out here: no run in this boot made it, and one near the top of the range
    /// would make `nextOpKey` overflow. A key from an earlier boot that is behind the clock
    /// passes: only the caller can tell where a key came from.
    func reuseOpKey(_ key: UInt64) -> Bool {
        guard key <= max(lastOpKey, Self.uptimeKey()) else { return false }
        lastOpKey = max(lastOpKey, key)
        return true
    }

    static func uptimeKey() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000 }

    func caller() -> WireCaller {
        var c = WireCaller()
        c.ident = connectID.rawValue
        c.hostname = configuration.hostname
        return c
    }

    func opRef(_ key: UInt64, zlib: Bool = false) -> WireOpRef {
        var r = WireOpRef()
        r.ident = connectID.rawValue
        r.opKey = key
        r.hostname = configuration.hostname
        r.zlib = zlib
        return r
    }

    /// What we tell a peer about ourselves in RegisterService.
    func ourPresence(towards peer: IPAddress?) -> WirePresence {
        var p = WirePresence()
        p.ident = connectID.rawValue
        let mine = NetworkInterfaces.bestLocalAddress(towards: peer, among: localAddresses)
        p.ip = mine?.isV4 == true ? mine!.description : ""
        p.ipv6 = mine?.isV4 == false ? mine!.description : ""
        p.port = UInt32(configuration.port)
        p.hostname = configuration.hostname
        p.apiVersion = 2
        p.authPort = UInt32(configuration.authPort)
        return p
    }
}

func describe(_ error: any Error) -> String {
    if let e = error as? RPCError { return "\(e.code): \(e.message)" }
    if let e = error as? LocalizedError, let d = e.errorDescription { return d }
    return String(describing: error)
}

/// A gRPC server running in its own task.
protocol ServerHandle: Sendable {
    func shutdown()
    func finished() async
}

final class RunningServer: ServerHandle, Sendable {
    let server: GRPCServer<PosixServer>
    let transport: PosixServer
    let task: Task<Void, Never>
    /// The transport's, when it was made with `ServerConnections.install`. Only `finished` uses it.
    let connections: ServerConnections?

    init(transport: PosixServer, services: [any RegistrableRPCService], connections: ServerConnections? = nil) {
        self.transport = transport
        self.connections = connections
        let server = GRPCServer(transport: transport, services: services)
        self.server = server
        task = Task { try? await server.serve() }
    }

    /// Waits until the listener is bound; throws if binding failed (e.g. port in use).
    func bound() async throws -> String {
        let address = try await transport.listeningAddress
        return String(describing: address)
    }

    func shutdown() { server.beginGracefulShutdown() }

    func finished() async {
        // Streams in flight (a long transfer) would hold a graceful shutdown open; give them a
        // moment, then cut them by closing their connections. Cancelling the task alone only
        // stops the connections reading: their streams then wait for the peer's keepalive, about
        // 15 s, and the peer never gets the end of what was queued.
        let t = task
        let connections = connections
        let cutoff = Task {
            guard (try? await Task.sleep(for: .seconds(2))) != nil else { return }
            connections?.closeAll()
            t.cancel()
        }
        await t.value
        cutoff.cancel()
    }
}
