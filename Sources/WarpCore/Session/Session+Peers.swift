// SPDX-License-Identifier: MPL-2.0

import Foundation
import GRPCCore
import WarpWire

/// Live state for one peer. Confined to the session actor.
final class PeerRecord {
    var snapshot: PeerSnapshot
    var address: IPAddress?
    /// Kept in the snapshot, so what is published can never drift from what is dialled.
    var port: UInt16 {
        get { snapshot.port }
        set { snapshot.port = newValue }
    }
    var authPort: UInt16 {
        get { snapshot.authPort }
        set { snapshot.authPort = newValue }
    }
    var link: PeerLink?
    var connectTask: Task<Void, Never>?
    var generation = 0
    var nudged = false
    /// When the record was made; the oldest unconnected ones go first (`forgetUnconnectedPeers`).
    let added = ContinuousClock.now
    /// The peer has been online: its certificate opened with our group code and it passed the
    /// duplex check (`peerOnline`). Such a record is never forgotten to make room.
    var wasOnline = false
    /// The user added this peer by address (`connect(toAddress:)`), which `isManual` does not
    /// tell apart from a registration anyone can send. Never forgotten to make room either.
    /// Kept in the snapshot (`PeerSnapshot.isUserAdded`), which the apps use for the same test.
    var userAdded: Bool {
        get { snapshot.isUserAdded }
        set { snapshot.isUserAdded = newValue }
    }
    /// The latest DNS-SD record seen while the peer was online, applied at the next dial
    /// (`discovered`, `dialTarget`).
    var announced: DiscoveredService?

    init(id: ConnectID, hostname: String, address: IPAddress?, port: UInt16, authPort: UInt16,
         apiVersion: String, manual: Bool) {
        snapshot = PeerSnapshot(id: id, hostname: hostname, displayName: "", userName: "",
                                address: address?.description, apiVersion: apiVersion,
                                state: .connecting, acceptsText: false, isManual: manual,
                                port: port, authPort: authPort)
        self.address = address
    }
}

struct DialTarget: Sendable {
    let address: IPAddress
    let port: UInt16
    let authPort: UInt16
    let apiVersion: String
    let hostname: String
}

struct DuplexTimeout: Error, LocalizedError {
    var errorDescription: String? { "the device did not connect back" }
}

/// The certificate a connection opened is the one another peer record is connected with.
struct SameDeviceError: Error, LocalizedError {
    let other: ConnectID
    var errorDescription: String? { "the same device is already connected as \(other)" }
}

/// The certificate a connection opened is our own: the name leads back to this device.
struct ThisDeviceError: Error, LocalizedError {
    var errorDescription: String? { "the address leads back to this device" }
}

extension WarpSession {
    // MARK: Discovery input

    func discovered(_ service: DiscoveredService) {
        guard service.ident != connectID else { return }
        guard service.isUsable, let address = service.preferredAddress, let hostname = service.hostname else { return }
        if let record = peerTable[service.ident] {
            if record.snapshot.state == .online {
                // DNS-SD is unauthenticated: anyone on the link can answer for this peer's
                // instance name. A live connection is pinned to the certificate our group code
                // opened, so a record must not tear it down or rewrite the peer (a registration
                // is held to the same rule, `manualRegistration`). It is kept for the next dial,
                // which comes only once this connection has failed: if the peer really moved,
                // that is where to look. Deployed peers likewise keep an online peer's
                // connection as it is.
                record.announced = service
                return
            }
            record.announced = nil
            let moved = record.address != address || record.port != service.port || record.authPort != service.authPort
            apply(service, to: record)
            switch record.snapshot.state {
            case .offline, .unreachable, .wrongGroupCode:
                restartConnection(service.ident)
            case .connecting, .awaitingDuplex, .online:
                if moved { restartConnection(service.ident) } else { emitPeer(record) }
            }
        } else {
            let record = PeerRecord(id: service.ident, hostname: hostname, address: address, port: service.port,
                                    authPort: service.authPort, apiVersion: service.apiVersion, manual: false)
            peerTable[service.ident] = record
            apply(service, to: record)
            log("Found \(hostname) (\(service.ident)) at \(address):\(service.port), api \(service.apiVersion)")
            restartConnection(service.ident)
            forgetUnconnectedPeers()
        }
    }

    /// Takes the address, ports and names a usable record gives, and its device type and SRV
    /// target, which are only shown.
    private func apply(_ service: DiscoveredService, to record: PeerRecord) {
        guard let address = service.preferredAddress, let hostname = service.hostname else { return }
        record.address = address
        record.port = service.port
        record.authPort = service.authPort
        record.snapshot.hostname = hostname
        record.snapshot.address = address.description
        record.snapshot.apiVersion = service.apiVersion
        record.snapshot.isManual = false
        record.snapshot.statedKind = service.deviceKind
        record.snapshot.keepsFinishedItems = service.keepsFinishedItems
        record.snapshot.srvTarget = service.target
    }

    func lostFromDiscovery(_ ident: ConnectID) {
        peerTable[ident]?.announced = nil
        guard let record = peerTable[ident], !record.snapshot.isManual else { return }
        // A live channel outranks a DNS-SD goodbye (peers withdraw and re-announce on restart);
        // the connection monitor notices a real departure. Only stop chasing unconnected peers.
        if record.snapshot.state != .online {
            dropConnection(ident, reason: .offline)
        }
    }

    // MARK: Connection management

    func restartConnection(_ id: ConnectID) {
        guard let record = peerTable[id] else { return }
        record.connectTask?.cancel()
        closeLink(record)
        record.generation = nextGeneration()
        record.nudged = false
        guard case .running = status, !termination.isTerminated else { return }
        let generation = record.generation
        record.snapshot.state = .connecting
        emitPeer(record)
        record.connectTask = Task { [weak self] in
            await self?.runConnection(id, generation: generation)
        }
    }

    func dropConnection(_ id: ConnectID, reason: PeerState?) {
        guard let record = peerTable[id] else { return }
        record.connectTask?.cancel()
        record.connectTask = nil
        closeLink(record)
        record.generation = nextGeneration()
        if let reason {
            record.snapshot.state = reason
            emitPeer(record)
            if reason != .online { failWaitingTransfers(with: id) }
        }
    }

    /// Re-establishes the connection to a peer on request.
    public func reconnect(_ peer: ConnectID) async {
        if peerTable[peer] != nil {
            discovery?.refresh(peer)
            restartConnection(peer)
        }
    }

    /// Looks for devices again (Refresh Devices): restarts the DNS-SD browse, so that fresh
    /// queries go out (`DNSSDDiscovery.restartBrowsing`), and dials again every known device that
    /// is offline, unreachable or on another group code (`isRetriedByRefresh`). Never stops the
    /// session, rebinds, re-announces, or touches a device that is online or awaiting duplex:
    /// either may carry a receive, and closing its channel cuts it. A device connecting is an
    /// attempt already under way. Ignored (false) unless the session runs, and within
    /// `refreshInterval` of the last refresh.
    @discardableResult public func refreshPeers() -> Bool {
        guard case .running = status, !termination.isTerminated, !stopping else { return false }
        let now = ContinuousClock.now
        if let last = lastRefresh, now - last < refreshInterval { return false }
        lastRefresh = now
        discovery?.restartBrowsing()
        // These records hold no channel (`runConnection` clears it before each of these states,
        // `dropConnection` too), so the restart closes nothing.
        let retried = peerTable.values.filter { Self.isRetriedByRefresh($0.snapshot.state) }.map(\.snapshot.id)
        for id in retried { restartConnection(id) }
        log("Looking for devices again; trying \(retried.count) that \(retried.count == 1 ? "is" : "are") not online")
        return true
    }

    static func isRetriedByRefresh(_ state: PeerState) -> Bool {
        switch state {
        case .offline, .unreachable, .wrongGroupCode: true
        case .connecting, .awaitingDuplex, .online: false
        }
    }

    func emitPeer(_ record: PeerRecord) { emit(.peer(record.snapshot)) }

    /// A discovered (not manual) peer that discovery no longer lists has left.
    func vanished(_ id: ConnectID, _ generation: Int) -> Bool {
        guard let r = isCurrent(id, generation), !r.snapshot.isManual, let discovery else { return false }
        return discovery.current(id) == nil
    }

    /// A generation no connection attempt of any record has had. Records are forgotten and made
    /// again under the same ident (`forgetUnconnectedPeers`), and an attempt of the old record
    /// that is still winding down must not pass for one of the new record's.
    private func nextGeneration() -> Int {
        lastGeneration += 1
        return lastGeneration
    }

    private func isCurrent(_ id: ConnectID, _ generation: Int) -> PeerRecord? {
        guard let r = peerTable[id], r.generation == generation else { return nil }
        return r
    }

    func dialTarget(_ id: ConnectID, _ generation: Int) -> DialTarget? {
        guard let r = isCurrent(id, generation) else { return nil }
        if let service = r.announced {
            // Seen while the peer was online (`discovered`). That connection is gone now.
            r.announced = nil
            apply(service, to: r)
        }
        guard let address = r.address else { return nil }
        return DialTarget(address: address, port: r.port, authPort: r.authPort,
                          apiVersion: r.snapshot.apiVersion, hostname: r.snapshot.hostname)
    }

    func setPeerState(_ id: ConnectID, _ generation: Int, _ state: PeerState) {
        guard let r = isCurrent(id, generation), r.snapshot.state != state else { return }
        let wasOnline = r.snapshot.state == .online
        r.snapshot.state = state
        emitPeer(r)
        if wasOnline && state != .online { failWaitingTransfers(with: id) }
    }

    /// False when this connection attempt is no longer current. Throws `SameDeviceError` when
    /// another record is connected with the same certificate.
    ///
    /// An instance name is only a claim: DNS-SD is unauthenticated, so a host without the group
    /// code can announce any number of names whose records lead to a real member. Each fetched
    /// that member's certificate, which opens with our group code, and the member answered the
    /// duplex check (it has a channel to us), so every name came online, each with its own
    /// allowance of offers (`maxOffersPerPeer`), which the same host could then fill over a TLS
    /// connection of its own, since the port asks for no client certificate. But every running
    /// instance makes a certificate of its own (deployed peers and this core make a new one at
    /// every start), so a certificate another record is connected with means this name is
    /// another one for that device: it stays unconnected, and keeps retrying, in case the other
    /// connection goes. Checked and installed in one step, so two names cannot both pass.
    ///
    /// Our own certificate is refused the same way (`ThisDeviceError`). A name whose record
    /// leads back to us (a registration or DNS-SD record giving our own address and ports, or
    /// relays to them) fetched our own certificate, which opens with our own group code, and
    /// sat in awaitingDuplex, which is enough to leave notes and offers: so a host without the
    /// group code, with no member anywhere, could leave them under any device name it liked.
    func installLink(_ id: ConnectID, _ generation: Int, _ link: PeerLink) throws -> Bool {
        guard let r = isCurrent(id, generation) else { return false }
        if isOwnCertificate(link.certificatePEM) { throw ThisDeviceError() }
        if let other = peerTable.values.first(where: { $0 !== r && $0.link?.certificatePEM == link.certificatePEM }) {
            throw SameDeviceError(other: other.snapshot.id)
        }
        r.link?.close()
        r.link = link
        return true
    }

    func isOwnCertificate(_ pem: String) -> Bool { pem == identity?.certificatePEM }

    func clearLink(_ id: ConnectID, _ generation: Int) {
        guard let r = isCurrent(id, generation) else { return }
        closeLink(r)
    }

    /// Closes `r`'s channel, if it has one. Offers are taken only over a channel (`hasChannel`),
    /// and when a channel that never came online goes, the offers still waiting go with it:
    /// otherwise offers left while a name sat in awaitingDuplex waited for ever, and a host
    /// could leave a fresh batch under each name it made.
    ///
    /// An online peer's offers are not failed here. When its connection is lost `setPeerState`
    /// fails them; when the user asks to reconnect it (`restartConnection`, which closes the
    /// channel while the record still reads online) they are kept, as they were before: both
    /// sides still show them waiting, and an accept on either side must still work. Failing
    /// them made an upstream receiver's later accept fail with "no such pending transfer".
    private func closeLink(_ r: PeerRecord) {
        guard let link = r.link else { return }
        link.close()
        r.link = nil
        if r.snapshot.state != .online { failWaitingTransfers(with: r.snapshot.id) }
    }

    func peerOnline(_ id: ConnectID, _ generation: Int, _ info: WirePeerInfo) {
        guard let r = isCurrent(id, generation) else { return }
        r.snapshot.displayName = Self.bounded(info.displayName)
        r.snapshot.userName = Self.bounded(info.accountName)
        r.snapshot.acceptsText = info.capabilities & 1 != 0
        r.snapshot.state = .online
        r.wasOnline = true
        log("Connected to \(r.snapshot.title) (\(id))")
        emitPeer(r)
    }

    /// True once direct registration is the right next step: discovery is off, or our real
    /// announcement has had time to reach the peer.
    func nudgeIsDue() -> Bool {
        guard configuration.useDiscovery else { return true }
        guard let at = announcedAt else { return false }
        return Date().timeIntervalSince(at) > 4
    }

    /// Asks the peer to add us, through its registration port. Deployed peers send their
    /// discovery queries only to themselves, so a peer that started after us may never have
    /// seen our announcement; this is the protocol's own manual-registration path.
    func nudge(_ id: ConnectID, _ generation: Int, _ target: DialTarget) async {
        guard let r = isCurrent(id, generation), !r.nudged, target.authPort != 0, target.apiVersion != "1",
              !termination.isTerminated else { return }
        r.nudged = true
        let presence = ourPresence(towards: target.address)
        log("\(target.hostname) has not connected back; registering with it directly.")
        do {
            _ = try await RegistrationCall.with(target.address, port: target.authPort,
                                                scope: configuration.allowedNetworkScope, channels: termination.clients) {
                try await $0.registerService(presence, options: .timeout(.seconds(5)))
            }
        } catch {
            log("Direct registration with \(target.hostname) failed: \(describe(error))")
        }
    }

    // MARK: The connection loop

    nonisolated func runConnection(_ id: ConnectID, generation: Int) async {
        var failures = 0
        // An aborted session dials no more, whatever its loops were doing (`abortNow`).
        while !Task.isCancelled, !termination.isTerminated {
            guard let target = await dialTarget(id, generation) else { return }
            await setPeerState(id, generation, .connecting)
            var link: PeerLink?
            do {
                let pem = try await fetchCertificate(target)
                let l = try PeerLink(address: target.address, port: target.port, certificatePEM: pem,
                                     scope: await configuration.allowedNetworkScope,
                                     channels: termination.clients, ownsChannels: false)
                link = l
                guard try await installLink(id, generation, l) else { l.close(); return }
                try await proveChannel(l)
                await setPeerState(id, generation, .awaitingDuplex)
                try await awaitDuplex(l, id: id, generation: generation, target: target)
                let info = try await l.warp.getRemoteMachineInfo(await caller(), options: .timeout(.seconds(10)))
                await peerOnline(id, generation, info)
                failures = 0
                await monitor(l)
                guard !Task.isCancelled else { l.close(); return }
                await setPeerState(id, generation, .unreachable("connection lost"))
            } catch CertificateFetchError.wrongGroupCode {
                link?.close()
                await clearLink(id, generation)
                await setPeerState(id, generation, .wrongGroupCode)
                await log("\(target.hostname) uses a different group code.")
                return
            } catch let error as ThisDeviceError {
                // Not a peer at all: no point in trying again. A new record for the name (a
                // registration, or DNS-SD giving another address) starts over.
                link?.close()
                await setPeerState(id, generation, .unreachable(describe(error)))
                await log("\(target.hostname) (\(id)) leads back to this device; not connecting to it.")
                return
            } catch {
                if Task.isCancelled { link?.close(); return }
                await setPeerState(id, generation, .unreachable(describe(error)))
                await log("Connection to \(target.hostname) failed: \(describe(error))")
            }
            link?.close()
            await clearLink(id, generation)
            failures += 1
            if failures >= 2, await vanished(id, generation) {
                await setPeerState(id, generation, .offline)
                return
            }
            let delay = min(30.0, 2.0 * pow(1.6, Double(failures)))
            try? await Task.sleep(for: .seconds(delay))
        }
    }

    nonisolated func fetchCertificate(_ target: DialTarget) async throws -> String {
        guard !termination.isTerminated else { throw WarpError.notRunning }
        let sealed: String
        if target.apiVersion == "1" || target.authPort == 0 {
            sealed = try await LegacyRegistration.request(target.address, port: target.port,
                                                          scope: await configuration.allowedNetworkScope)
        } else {
            let query = CertificateRequest.query(asking: target.address, hostname: await configuration.hostname)
            sealed = try await RegistrationCall.with(target.address, port: target.authPort,
                                                     scope: await configuration.allowedNetworkScope,
                                                     channels: termination.clients) {
                try await $0.requestCertificate(query, options: .timeout(.seconds(5))).box
            }
        }
        return try CertificateRequest.open(sealed, key: await groupKey)
    }

    /// Returns once `link` has completed its TLS handshake, which only the holder of the
    /// certificate's key can do; deployed peers likewise wait for their channel to be ready
    /// before they count as awaiting duplex. A link is made without connecting, and a name
    /// counted as awaiting duplex at once, which is enough to leave notes and offers
    /// (`hasChannel`): so a host without the group code that served a certificate box it had
    /// seen on the plaintext registration port, of a member not connected to us, could leave
    /// them for as long as our duplex check took to fail. Deployed peers answer Ping from
    /// anyone; one that does not know it still answers.
    nonisolated func proveChannel(_ link: PeerLink) async throws {
        try await link.prove(as: await caller(), timeout: .seconds(5))
    }

    /// Waits until the peer confirms it has its own channel to us.
    nonisolated func awaitDuplex(_ link: PeerLink, id: ConnectID, generation: Int, target: DialTarget) async throws {
        let me = await caller()
        if target.apiVersion == "1" {
            for _ in 0..<11 {
                if let r = try? await link.warp.checkDuplexConnection(me, options: .timeout(.seconds(5))), r.ready { return }
                try await Task.sleep(for: .seconds(1))
            }
            throw DuplexTimeout()
        }
        // The peer holds each call up to ~5 s. A miss usually means it has not seen our real
        // announcement yet; the flush dance delays that ~6 s after start, and the peer's own
        // discovery then connects back. Only when it still has not, once our announcement has
        // been out a while, register with it directly. Nudging earlier collides with that
        // discovery path and can leave a multi-homed peer pinned to a stale certificate.
        for round in 0..<4 {
            do {
                let r = try await link.warp.waitingForDuplex(me, options: .timeout(.seconds(10)))
                if r.ready { return }
            } catch let e as RPCError where e.code == .deadlineExceeded {
                // The peer has no channel back to us yet.
            } catch let e as RPCError where e.code == .unavailable && round < 3 {
                try await Task.sleep(for: .seconds(1))
                continue
            }
            if await nudgeIsDue() { await nudge(id, generation, target) }
            try Task.checkCancellation()
        }
        throw DuplexTimeout()
    }

    /// Returns when the peer stops answering. Deployed peers answer Ping unconditionally.
    nonisolated func monitor(_ link: PeerLink) async {
        var misses = 0
        let me = await caller()
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(misses == 0 ? 10 : 2))
            if Task.isCancelled { return }
            do {
                _ = try await link.warp.ping(me, options: .timeout(.seconds(5)))
                misses = 0
            } catch {
                misses += 1
                if misses >= 3 { return }
            }
        }
    }

    // MARK: Server-side peer questions

    /// Whether we hold a channel to `ident`: a link to a certificate that opened with our group
    /// code and is not our own (`installLink`).
    func hasChannel(to ident: String) -> Bool {
        guard let r = peerTable[ConnectID(rawValue: ident)], let link = r.link,
              !isOwnCertificate(link.certificatePEM) else { return false }
        return r.snapshot.state == .awaitingDuplex || r.snapshot.state == .online
    }

    /// The peer is asking whether we have a channel to it. If we have never heard of it, it
    /// found us first: look for it in discovery so we start connecting while it waits.
    ///
    /// A peer we hold as online that asks again is connecting to us anew: it may have restarted
    /// on the same address and ports (an iOS share sheet's next session does), and our channel
    /// to its old server is then dead until `monitor` notices, up to half a minute, while it
    /// already sends offers we would pull over that channel and fail at once. So the channel is
    /// checked before the answer, and a dead one replaced: the peer waits for the new one.
    func peerAskedForDuplex(_ ident: String, remote: String) async {
        let id = ConnectID(rawValue: ident)
        if peerTable[id] == nil, let service = discovery?.current(id), service.isUsable {
            discovered(service)
        } else if let r = peerTable[id], case .unreachable = r.snapshot.state {
            restartConnection(id)
        } else if let r = peerTable[id], r.snapshot.state == .online, let link = r.link {
            let generation = r.generation
            let me = caller()
            if (try? await link.warp.ping(me, options: .timeout(.seconds(2)))) == nil,
               let now = peerTable[id], now.generation == generation {
                log("\(now.snapshot.title) is connecting again and our channel to it no longer answers; reconnecting.")
                restartConnection(id)
            }
        }
    }

    func localPeerInfo() -> WirePeerInfo {
        var info = WirePeerInfo()
        info.displayName = configuration.displayName
        info.accountName = configuration.userName
        info.capabilities = 1
        return info
    }

    func isKnownPeer(_ ident: String) -> Bool { peerTable[ConnectID(rawValue: ident)] != nil }

    /// SendTextMessage. Held to the rule offers are (`offerReceived`): only from a peer whose
    /// certificate opened with our group code and that we hold a channel to. A record alone
    /// proves nothing: RegisterService is plaintext and makes one for any ident it is told, and
    /// the TLS port asks for no client certificate, so a host without the group code could
    /// otherwise register an ident and leave notes under it without end.
    ///
    /// A session that takes nothing (`WarpConfiguration.acceptsIncoming` off) refuses every note
    /// first, with UNAVAILABLE "not receiving", and keeps nothing.
    func textReceived(_ note: WireNote) throws {
        guard configuration.acceptsIncoming else {
            throw RPCError(code: .unavailable, message: Self.notReceiving)
        }
        let id = ConnectID(rawValue: note.ident)
        guard let peer = peerTable[id] else { throw RPCError(code: .notFound, message: "unknown sender") }
        guard hasChannel(to: note.ident) else { throw RPCError(code: .failedPrecondition, message: "not connected") }
        // The reference app sends whatever is in its message field, including nothing. A note
        // without text carries no information; acknowledge it (the caller replies OK) but do
        // not surface it.
        guard !note.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            log("Ignored an empty message from \(peer.snapshot.title)")
            return
        }
        let n = TextNote(id: UUID(), peer: id, direction: .incoming, text: note.text, date: Date())
        keepNote(n)
        emit(.text(n))
    }

    /// RegisterService from a peer: create or refresh it and connect.
    func manualRegistration(_ p: WirePresence, remote: String) -> WirePresence {
        let id = ConnectID(rawValue: p.ident)
        let remoteIP = Self.parsePeerAddress(remote)
        guard !p.ident.isEmpty, id != connectID else { return ourPresence(towards: remoteIP) }
        // Plaintext, from anyone: a record keeps its ident and hostname for as long as it lives,
        // and 256 registrations with 3 MB hostnames held 730 MiB (`maxUnconnectedPeers` caps the
        // records, not what each keeps). Deployed idents are DNS-SD instance names (one label,
        // at most 63 bytes) and hostnames DNS names.
        guard Self.isPlausiblePeerName(p.ident), Self.isPlausiblePeerName(p.hostname) else {
            log("Ignored a registration with a \(p.ident.utf8.count)-byte ident and a \(p.hostname.utf8.count)-byte hostname")
            return ourPresence(towards: remoteIP)
        }
        // Dial back where the call actually came from; the claimed address is only a fallback.
        // Otherwise anyone could make us connect to an arbitrary host and port.
        let address = remoteIP ?? IPAddress(p.ip) ?? IPAddress(p.ipv6)
        // A registration must not hijack a working connection: the ident is self-asserted.
        if let existing = peerTable[id], existing.snapshot.state == .online {
            return ourPresence(towards: existing.address ?? address)
        }
        upsertManual(id: id, hostname: p.hostname, address: address, port: UInt16(clamping: p.port),
                     authPort: UInt16(clamping: p.authPort), apiVersion: String(p.apiVersion))
        return ourPresence(towards: address)
    }

    func upsertManual(id: ConnectID, hostname: String, address: IPAddress?, port: UInt16, authPort: UInt16,
                      apiVersion: String, userAdded: Bool = false) {
        let port = port == 0 ? 42000 : port
        if let r = peerTable[id] {
            if userAdded { r.userAdded = true }
            if r.snapshot.state == .online, r.address == address { return }
            r.address = address ?? r.address
            r.port = port
            r.authPort = authPort
            r.snapshot.hostname = hostname.isEmpty ? r.snapshot.hostname : hostname
            r.snapshot.address = r.address?.description
            r.snapshot.apiVersion = apiVersion
        } else {
            let r = PeerRecord(id: id, hostname: hostname, address: address, port: port, authPort: authPort,
                               apiVersion: apiVersion, manual: true)
            r.userAdded = userAdded
            peerTable[id] = r
            log("Registered \(hostname) (\(id)) at \(address?.description ?? "?") by address")
        }
        restartConnection(id)
        forgetUnconnectedPeers()
    }

    /// Keeps at most `maxUnconnectedPeers` records that are unproven (not online, never online,
    /// and not added by the user), forgetting the oldest first and stopping their connection
    /// loops. RegisterService is plaintext and makes a record for any ident it is told, and a
    /// manual record never vanishes, so each one's loop redialled for ever: 3,000 registrations
    /// made 3,000 records and loops.
    ///
    /// A peer that has been online, or that the user added, is never forgotten here: such
    /// records are few, and a flood's records, always the newest, once pushed out every one of
    /// them that was not online at that moment: a phone asleep, a peer added by address on
    /// another subnet, and after a restart of the service (a network or settings change, an
    /// iOS resume) every peer, all reconnecting. An upstream peer added by address keeps
    /// dialling its cached certificate and never registers again, so it was lost for good.
    func forgetUnconnectedPeers() {
        let unproven = peerTable.values.filter { $0.snapshot.state != .online && !$0.wasOnline && !$0.userAdded }
        let excess = unproven.count - Self.maxUnconnectedPeers
        guard excess > 0 else { return }
        for r in unproven.sorted(by: { $0.added < $1.added }).prefix(excess) {
            let id = r.snapshot.id
            removeRecord(id)
            emit(.peerRemoved(id))
            log("Forgot \(r.snapshot.hostname) (\(id)): too many devices that are not connected")
        }
    }

    /// Drops `id`'s record, stopping its connection loop and closing any channel to it. Every
    /// record the session drops goes through here (`forget`, `forgetUnconnectedPeers`).
    ///
    /// DNS-SD is told to report the device again (`DNSSDDiscovery.reportAgain`): a browse
    /// restart (Refresh Devices) reports a record only if it changed, as the session keeps one
    /// for every device it was told of, and a device it dropped that is still on the network
    /// must come back as a new record (`discovered`).
    private func removeRecord(_ id: ConnectID) {
        dropConnection(id, reason: nil)   // cancels its loop and closes its channel
        peerTable[id] = nil
        discovery?.reportAgain(id)
    }

    /// Forgets a device at the user's request: stops dialling it, closes any channel to it, and
    /// drops its record, its transfer records and its notes. Files it sent stay where they are.
    /// Its certificate goes with the record: the only copy is its channel's (`PeerLink`), and
    /// every dial fetches the certificate afresh (`runConnection`), so a comeback starts clean.
    /// Emits `.transferRemoved` for each transfer record and then `.peerRemoved`, also for a
    /// device no longer known, so that a caller waiting for it always gets it.
    ///
    /// False, changing nothing, while the device is online or a transfer with it is busy
    /// (`TransferRecord.isBusy`): forgetting must never stop a transfer without saying so.
    ///
    /// A device still on the network comes back as a new record when DNS-SD reports it again
    /// (`discovered`, also after `refreshPeers`: `removeRecord` has the restart report its record
    /// even unchanged), when it asks whether we have a channel to it (`peerAskedForDuplex`), or
    /// when it registers. Until then its offers and notes are refused as from an unknown device.
    @discardableResult public func forget(_ peer: ConnectID) -> Bool {
        if let r = peerTable[peer] {
            guard r.snapshot.state != .online,
                  !transferTable.values.contains(where: { $0.snapshot.id.peer == peer && $0.isBusy })
            else { return false }
            removeRecord(peer)
            log("Forgot \(r.snapshot.title) (\(peer)) at the user's request")
        } else {
            // Not known (any more): a record dropped earlier asked for this already
            // (`removeRecord`); asking again does no harm.
            discovery?.reportAgain(peer)
        }
        for id in transferTable.keys where id.peer == peer {
            transferTable[id] = nil
            emit(.transferRemoved(id))
        }
        notes.removeAll { $0.peer == peer }
        emit(.peerRemoved(peer))
        return true
    }

    static let maxUnconnectedPeers = 256

    /// The most an ident, hostname, display or account name a peer gives us may take, in UTF-8
    /// bytes. Deployed idents are at most 63 (a DNS-SD instance name is one DNS label), and
    /// hostnames DNS names (at most 253).
    static let maxPeerNameBytes = 255

    static func isPlausiblePeerName(_ s: String) -> Bool { s.utf8.count <= maxPeerNameBytes }

    /// `s` cut to its first `maxPeerNameBytes` bytes, at a scalar boundary: names an online peer
    /// tells us about itself (`peerOnline`), which a group member chooses freely.
    static func bounded(_ s: String) -> String {
        guard s.utf8.count > maxPeerNameBytes else { return s }
        var kept = String.UnicodeScalarView(), bytes = 0
        for scalar in s.unicodeScalars {
            bytes += UTF8.width(scalar)
            guard bytes <= maxPeerNameBytes else { break }
            kept.append(scalar)
        }
        return String(kept)
    }

    /// Adds a peer by address, for networks where discovery does not reach.
    /// Accepts "ip", "ip:authPort", "[v6]:authPort" or a "warpinator://" URL.
    public func connect(toAddress text: String) async throws {
        guard case .running = status, !termination.isTerminated else { throw WarpError.notRunning }
        guard let (ip, port) = Self.parseManualAddress(text) else { throw WarpError.invalidAddress(text) }
        let presence = ourPresence(towards: ip)
        let reply: WirePresence
        do {
            reply = try await RegistrationCall.with(ip, port: port, scope: configuration.allowedNetworkScope,
                                                    channels: termination.clients) {
                try await $0.registerService(presence, options: .timeout(.seconds(5)))
            }
        } catch {
            throw WarpError.registrationFailed(describe(error))
        }
        guard !reply.ident.isEmpty, reply.ident != connectID.rawValue else {
            throw WarpError.registrationFailed("the device did not identify itself")
        }
        guard Self.isPlausiblePeerName(reply.ident), Self.isPlausiblePeerName(reply.hostname) else {
            throw WarpError.registrationFailed("the device gave an implausibly long name")
        }
        let address = IPAddress(reply.ip) ?? IPAddress(reply.ipv6) ?? ip
        upsertManual(id: ConnectID(rawValue: reply.ident), hostname: reply.hostname, address: address,
                     port: UInt16(clamping: reply.port), authPort: reply.authPort == 0 ? port : UInt16(clamping: reply.authPort),
                     apiVersion: String(reply.apiVersion == 0 ? 2 : reply.apiVersion), userAdded: true)
    }

    static func parseManualAddress(_ text: String) -> (IPAddress, UInt16)? {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for scheme in ["warpinator://", "warp://"] where s.lowercased().hasPrefix(scheme) {
            s = String(s.dropFirst(scheme.count))
        }
        if let q = s.firstIndex(where: { $0 == "?" || $0 == "/" }) { s = String(s[..<q]) }
        var host = s
        var port: UInt16 = 42001
        if s.hasPrefix("["), let close = s.firstIndex(of: "]") {
            host = String(s[s.index(after: s.startIndex)..<close])
            let rest = s[s.index(after: close)...]
            if rest.hasPrefix(":") {
                guard let p = UInt16(rest.dropFirst()) else { return nil }
                port = p
            }
        } else if s.filter({ $0 == ":" }).count == 1, let colon = s.firstIndex(of: ":") {
            host = String(s[..<colon])
            guard let p = UInt16(s[s.index(after: colon)...]) else { return nil }
            port = p
        }
        guard let ip = IPAddress(host), port != 0 else { return nil }
        return (ip, port)
    }

    /// "ipv4:1.2.3.4:5678" or "ipv6:[::1]:5678" -> address.
    static func parsePeerAddress(_ peer: String) -> IPAddress? {
        let body = peer.split(separator: ":", maxSplits: 1).last.map(String.init) ?? peer
        if body.hasPrefix("["), let close = body.firstIndex(of: "]") {
            return IPAddress(String(body[body.index(after: body.startIndex)..<close]))
        }
        if let colon = body.lastIndex(of: ":") { return IPAddress(String(body[..<colon])) }
        return IPAddress(body)
    }
}
