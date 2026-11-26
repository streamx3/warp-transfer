// SPDX-License-Identifier: MPL-2.0

import Foundation
import GRPCCore
import WarpWire

/// Live state for one peer. Confined to the session actor.
final class PeerRecord {
    var snapshot: PeerSnapshot
    var address: IPAddress?
    var port: UInt16
    var authPort: UInt16
    var link: PeerLink?
    var connectTask: Task<Void, Never>?
    var generation = 0
    var nudged = false

    init(id: ConnectID, hostname: String, address: IPAddress?, port: UInt16, authPort: UInt16,
         apiVersion: String, manual: Bool) {
        snapshot = PeerSnapshot(id: id, hostname: hostname, displayName: "", userName: "",
                                address: address?.description, apiVersion: apiVersion,
                                state: .connecting, acceptsText: false, isManual: manual)
        self.address = address
        self.port = port
        self.authPort = authPort
    }
}

struct DialTarget: Sendable {
    let address: IPAddress
    let port: UInt16
    let authPort: UInt16
    let apiVersion: String
    let hostname: String
}

enum CertificateFetchError: Error, LocalizedError {
    case wrongGroupCode
    case noCertificate
    case legacyTimeout

    var errorDescription: String? {
        switch self {
        case .wrongGroupCode: "different group code"
        case .noCertificate: "the device sent no usable certificate"
        case .legacyTimeout: "no answer to the certificate request"
        }
    }
}

struct DuplexTimeout: Error, LocalizedError {
    var errorDescription: String? { "the device did not connect back" }
}

extension WarpSession {
    // MARK: Discovery input

    func discovered(_ service: DiscoveredService) {
        guard service.ident != connectID else { return }
        guard service.isUsable, let address = service.preferredAddress, let hostname = service.hostname else { return }
        if let record = peerTable[service.ident] {
            let moved = record.address != address || record.port != service.port || record.authPort != service.authPort
            record.address = address
            record.port = service.port
            record.authPort = service.authPort
            record.snapshot.hostname = hostname
            record.snapshot.address = address.description
            record.snapshot.apiVersion = service.apiVersion
            record.snapshot.isManual = false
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
            log("Found \(hostname) (\(service.ident)) at \(address):\(service.port), api \(service.apiVersion)")
            restartConnection(service.ident)
        }
    }

    func lostFromDiscovery(_ ident: ConnectID) {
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
        record.link?.close()
        record.link = nil
        record.generation += 1
        record.nudged = false
        guard case .running = status else { return }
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
        record.link?.close()
        record.link = nil
        record.generation += 1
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

    func emitPeer(_ record: PeerRecord) { emit(.peer(record.snapshot)) }

    /// A discovered (not manual) peer that discovery no longer lists has left.
    func vanished(_ id: ConnectID, _ generation: Int) -> Bool {
        guard let r = isCurrent(id, generation), !r.snapshot.isManual, let discovery else { return false }
        return discovery.current(id) == nil
    }

    private func isCurrent(_ id: ConnectID, _ generation: Int) -> PeerRecord? {
        guard let r = peerTable[id], r.generation == generation else { return nil }
        return r
    }

    func dialTarget(_ id: ConnectID, _ generation: Int) -> DialTarget? {
        guard let r = isCurrent(id, generation), let address = r.address else { return nil }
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

    func installLink(_ id: ConnectID, _ generation: Int, _ link: PeerLink) -> Bool {
        guard let r = isCurrent(id, generation) else { return false }
        r.link?.close()
        r.link = link
        return true
    }

    func clearLink(_ id: ConnectID, _ generation: Int) {
        guard let r = isCurrent(id, generation) else { return }
        r.link?.close()
        r.link = nil
    }

    func peerOnline(_ id: ConnectID, _ generation: Int, _ info: WirePeerInfo) {
        guard let r = isCurrent(id, generation) else { return }
        r.snapshot.displayName = info.displayName
        r.snapshot.userName = info.accountName
        r.snapshot.acceptsText = info.capabilities & 1 != 0
        r.snapshot.state = .online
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
        guard let r = isCurrent(id, generation), !r.nudged, target.authPort != 0, target.apiVersion != "1" else { return }
        r.nudged = true
        let presence = ourPresence(towards: target.address)
        log("\(target.hostname) has not connected back; registering with it directly.")
        do {
            _ = try await RegistrationCall.with(target.address, port: target.authPort) {
                try await $0.registerService(presence, options: .timeout(.seconds(5)))
            }
        } catch {
            log("Direct registration with \(target.hostname) failed: \(describe(error))")
        }
    }

    // MARK: The connection loop

    nonisolated func runConnection(_ id: ConnectID, generation: Int) async {
        var failures = 0
        while !Task.isCancelled {
            guard let target = await dialTarget(id, generation) else { return }
            await setPeerState(id, generation, .connecting)
            var link: PeerLink?
            do {
                let pem = try await fetchCertificate(target)
                let l = try PeerLink(address: target.address, port: target.port, certificatePEM: pem)
                link = l
                guard await installLink(id, generation, l) else { l.close(); return }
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
        let sealed: String
        if target.apiVersion == "1" || target.authPort == 0 {
            sealed = try await LegacyRegistration.request(target.address, port: target.port)
        } else {
            var q = WireCertQuery()
            q.ip = target.address.hostForURL
            q.hostname = await configuration.hostname
            let query = q
            sealed = try await RegistrationCall.with(target.address, port: target.authPort) {
                try await $0.requestCertificate(query, options: .timeout(.seconds(5))).box
            }
        }
        let key = await groupKey
        do {
            let pem = try CertEnvelope.open(sealed, key: key)
            guard let text = String(data: pem, encoding: .utf8), text.contains("BEGIN CERTIFICATE") else {
                throw CertificateFetchError.noCertificate
            }
            return text
        } catch CertEnvelope.OpenError.wrongGroupCode {
            throw CertificateFetchError.wrongGroupCode
        } catch let e as CertificateFetchError {
            throw e
        } catch {
            throw CertificateFetchError.noCertificate
        }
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

    func hasChannel(to ident: String) -> Bool {
        guard let r = peerTable[ConnectID(rawValue: ident)] else { return false }
        return r.snapshot.state == .awaitingDuplex || r.snapshot.state == .online
    }

    /// The peer is asking whether we have a channel to it. If we have never heard of it, it
    /// found us first: look for it in discovery so we start connecting while it waits.
    func peerAskedForDuplex(_ ident: String, remote: String) {
        let id = ConnectID(rawValue: ident)
        if peerTable[id] == nil, let service = discovery?.current(id), service.isUsable {
            discovered(service)
        } else if let r = peerTable[id], case .unreachable = r.snapshot.state {
            restartConnection(id)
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

    func textReceived(_ note: WireNote) {
        let id = ConnectID(rawValue: note.ident)
        guard let peer = peerTable[id] else { return }
        // The reference app sends whatever is in its message field, including nothing. A note
        // without text carries no information; acknowledge it (the caller replies OK) but do
        // not surface it.
        guard !note.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            log("Ignored an empty message from \(peer.snapshot.title)")
            return
        }
        let n = TextNote(id: UUID(), peer: id, direction: .incoming, text: note.text, date: Date())
        notes.append(n)
        emit(.text(n))
    }

    /// RegisterService from a peer: create or refresh it and connect.
    func manualRegistration(_ p: WirePresence, remote: String) -> WirePresence {
        let id = ConnectID(rawValue: p.ident)
        let remoteIP = Self.parsePeerAddress(remote)
        guard !p.ident.isEmpty, id != connectID else { return ourPresence(towards: remoteIP) }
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

    func upsertManual(id: ConnectID, hostname: String, address: IPAddress?, port: UInt16, authPort: UInt16, apiVersion: String) {
        let port = port == 0 ? 42000 : port
        if let r = peerTable[id] {
            if r.snapshot.state == .online, r.address == address { return }
            r.address = address ?? r.address
            r.port = port
            r.authPort = authPort
            r.snapshot.hostname = hostname.isEmpty ? r.snapshot.hostname : hostname
            r.snapshot.address = r.address?.description
            r.snapshot.apiVersion = apiVersion
        } else {
            peerTable[id] = PeerRecord(id: id, hostname: hostname, address: address, port: port, authPort: authPort,
                                   apiVersion: apiVersion, manual: true)
            log("Registered \(hostname) (\(id)) at \(address?.description ?? "?") by address")
        }
        restartConnection(id)
    }

    /// Adds a peer by address, for networks where discovery does not reach.
    /// Accepts "ip", "ip:authPort", "[v6]:authPort" or a "warpinator://" URL.
    public func connect(toAddress text: String) async throws {
        guard case .running = status else { throw WarpError.notRunning }
        guard let (ip, port) = Self.parseManualAddress(text) else { throw WarpError.invalidAddress(text) }
        let presence = ourPresence(towards: ip)
        let reply: WirePresence
        do {
            reply = try await RegistrationCall.with(ip, port: port) {
                try await $0.registerService(presence, options: .timeout(.seconds(5)))
            }
        } catch {
            throw WarpError.registrationFailed(describe(error))
        }
        guard !reply.ident.isEmpty, reply.ident != connectID.rawValue else {
            throw WarpError.registrationFailed("the device did not identify itself")
        }
        let address = IPAddress(reply.ip) ?? IPAddress(reply.ipv6) ?? ip
        upsertManual(id: ConnectID(rawValue: reply.ident), hostname: reply.hostname, address: address,
                     port: UInt16(clamping: reply.port), authPort: reply.authPort == 0 ? port : UInt16(clamping: reply.authPort),
                     apiVersion: String(reply.apiVersion == 0 ? 2 : reply.apiVersion))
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
