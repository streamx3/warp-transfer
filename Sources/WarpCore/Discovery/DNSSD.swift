// SPDX-License-Identifier: MPL-2.0

import dnssd
import Foundation

/// What the browser learned about one advertised instance.
public struct DiscoveredService: Sendable, Equatable {
    public var ident: ConnectID
    public var hostname: String?
    /// "1" when the record lacks api-version or auth-port (legacy peers), else its value.
    public var apiVersion: String
    public var authPort: UInt16
    public var port: UInt16
    public var isFlush: Bool
    public var addresses: [IPAddress]
    /// TXT `device-type`, when it names a kind we know. This port's addition; upstream sends none.
    public var deviceKind: DeviceKind? = nil
    /// The SRV target as resolved ("Andrews-iPhone.local.", or for upstream the instance name
    /// itself), at most 255 bytes. Shown in place of a placeholder host name, never dialled by name.
    public var target: String? = nil

    /// The address to dial: IPv4 preferred, as deployed peers do.
    public var preferredAddress: IPAddress? {
        addresses.first(where: \.isV4) ?? addresses.first
    }

    /// Ready to act on: a real (non-flush) record with a hostname and somewhere to dial.
    public var isUsable: Bool { !isFlush && hostname != nil && preferredAddress != nil && port != 0 }
}

public enum DiscoveryEvent: Sendable {
    case updated(DiscoveredService)
    case removed(ConnectID)
    case advertised(ConnectID)
    /// Someone else holds our instance name. The ident must be regenerated.
    case nameConflict
    /// Local-network permission refused (iOS/macOS privacy), or another hard error.
    case failed(code: Int32, what: String)
}

/// Thin, queue-confined wrapper over `<dns_sd.h>`. All C callbacks land on `queue`, and all
/// mutable state is touched only there.
public final class DNSSDDiscovery: @unchecked Sendable {
    fileprivate let queue = DispatchQueue(label: "warpcore.dnssd")
    private let continuation: AsyncStream<DiscoveryEvent>.Continuation
    public let events: AsyncStream<DiscoveryEvent>

    private var registration: DNSServiceRef?
    private var registrationContext: Unmanaged<Callback>?
    private var browseRef: DNSServiceRef?
    private var browseContext: Unmanaged<Callback>?
    private var instances: [String: Instance] = [:]
    private var selfIdent: ConnectID?
    private var danceGeneration = 0

    /// C callbacks get one of these as their context; it routes back to the owner.
    fileprivate final class Callback {
        weak var owner: DNSSDDiscovery?
        let name: String
        init(owner: DNSSDDiscovery, name: String) { self.owner = owner; self.name = name }
    }

    private final class Instance {
        var interfaces: Set<UInt32> = []
        var resolve: DNSServiceRef?
        var resolveContext: Unmanaged<Callback>?
        var addrQuery: DNSServiceRef?
        var addrContext: Unmanaged<Callback>?
        var target: String?
        var service: DiscoveredService

        init(ident: ConnectID) {
            service = DiscoveredService(ident: ident, hostname: nil, apiVersion: "1", authPort: 0,
                                        port: 0, isFlush: false, addresses: [])
        }

        func cancelAddr() {
            if let a = addrQuery { DNSServiceRefDeallocate(a); addrQuery = nil }
            addrContext?.release(); addrContext = nil
        }

        func cancelAll() {
            cancelAddr()
            if let r = resolve { DNSServiceRefDeallocate(r); resolve = nil }
            resolveContext?.release(); resolveContext = nil
        }
    }

    public init() {
        var c: AsyncStream<DiscoveryEvent>.Continuation!
        events = AsyncStream(bufferingPolicy: .unbounded) { c = $0 }
        continuation = c
    }

    deinit {
        if let r = registration { DNSServiceRefDeallocate(r) }
        registrationContext?.release()
        if let b = browseRef { DNSServiceRefDeallocate(b) }
        browseContext?.release()
        for i in instances.values { i.cancelAll() }
        continuation.finish()
    }

    // MARK: Advertising

    public struct Advertisement: Sendable {
        public var ident: ConnectID
        public var hostname: String
        public var port: UInt16
        public var authPort: UInt16
        /// Flip this between launches so the real TXT bytes never repeat the previous run's.
        /// mDNSResponder withdraws only the PTR record, so peers can still hold the old TXT;
        /// identical bytes would let some peers keep seeing the stale "flush" record instead.
        public var alternateKeyOrder: Bool
        public var flushDelay: Double
        /// Sent as `device-type`, last in the real record; nothing is sent when nil.
        public var deviceKind: DeviceKind?

        public init(ident: ConnectID, hostname: String, port: UInt16, authPort: UInt16,
                    alternateKeyOrder: Bool, flushDelay: Double = 3, deviceKind: DeviceKind? = nil) {
            self.ident = ident; self.hostname = hostname; self.port = port; self.authPort = authPort
            self.alternateKeyOrder = alternateKeyOrder; self.flushDelay = flushDelay
            self.deviceKind = deviceKind
        }
    }

    /// The real record's entries. Upstream's four keys, in one of two orders that alternate
    /// between launches, then our `device-type`, always last, so the two orders still differ.
    static func realTXT(hostname: String, authPort: UInt16, deviceKind: DeviceKind?, alternate: Bool) -> [(String, String)] {
        var keys: [(String, String)] = [
            ("hostname", hostname), ("api-version", "2"),
            ("auth-port", String(authPort)), ("type", "real"),
        ]
        if alternate { keys = [keys[0], keys[3], keys[1], keys[2]] }
        if let deviceKind { keys.append(("device-type", deviceKind.token)) }
        return keys
    }

    /// The flush record's entries, as upstream sends them (src/server.py:107-112).
    static func flushTXT(hostname: String) -> [(String, String)] {
        [("hostname", hostname), ("type", "flush")]
    }

    /// RFC 6763 TXT bytes: each entry one length-prefixed string, cut at 255 bytes.
    static func encodeTXT(_ entries: [(String, String)]) -> [UInt8] {
        var bytes: [UInt8] = []
        for (k, v) in entries {
            let entry = Array("\(k)=\(v)".utf8.prefix(255))
            bytes.append(UInt8(entry.count)); bytes += entry
        }
        return bytes
    }

    /// Publishes a throwaway `type=flush` record, withdraws it, then publishes the real one,
    /// so peers that cached a previous run under the same name see a fresh arrival.
    public func advertise(_ ad: Advertisement) {
        queue.async { [self] in
            stopAdvertisingLocked()
            selfIdent = ad.ident
            let generation = danceGeneration
            register(ad, txt: Self.flushTXT(hostname: ad.hostname))
            queue.asyncAfter(deadline: .now() + ad.flushDelay) { [self] in
                guard generation == danceGeneration else { return }
                deallocateRegistration()
                queue.asyncAfter(deadline: .now() + ad.flushDelay) { [self] in
                    guard generation == danceGeneration else { return }
                    let keys = Self.realTXT(hostname: ad.hostname, authPort: ad.authPort,
                                            deviceKind: ad.deviceKind, alternate: ad.alternateKeyOrder)
                    if register(ad, txt: keys) {
                        continuation.yield(.advertised(ad.ident))
                    }
                }
            }
        }
    }

    public func stopAdvertising() {
        queue.sync { stopAdvertisingLocked() }
    }

    private func stopAdvertisingLocked() {
        danceGeneration += 1
        deallocateRegistration()
    }

    private func deallocateRegistration() {
        if let r = registration { DNSServiceRefDeallocate(r); registration = nil }
        registrationContext?.release(); registrationContext = nil
    }

    @discardableResult
    private func register(_ ad: Advertisement, txt: [(String, String)]) -> Bool {
        let bytes = Self.encodeTXT(txt)
        let ctx = Unmanaged.passRetained(Callback(owner: self, name: ad.ident.rawValue))
        var ref: DNSServiceRef?
        let err = bytes.withUnsafeBufferPointer { buf in
            DNSServiceRegister(&ref, DNSServiceFlags(kDNSServiceFlagsNoAutoRename), 0,
                               ad.ident.rawValue, Discovery.serviceType, nil, nil,
                               ad.port.bigEndian, UInt16(buf.count), buf.baseAddress,
                               { _, _, err, _, _, _, ctx in
                                   guard let ctx else { return }
                                   let cb = Unmanaged<Callback>.fromOpaque(ctx).takeUnretainedValue()
                                   cb.owner?.registrationReply(err)
                               }, ctx.toOpaque())
        }
        guard err == kDNSServiceErr_NoError, let ref else {
            ctx.release()
            continuation.yield(.failed(code: err, what: "register"))
            return false
        }
        DNSServiceSetDispatchQueue(ref, queue)
        registration = ref
        registrationContext = ctx
        return true
    }

    private func registrationReply(_ err: DNSServiceErrorType) {
        if err == kDNSServiceErr_NameConflict {
            stopAdvertisingLocked()
            continuation.yield(.nameConflict)
        } else if err != kDNSServiceErr_NoError {
            continuation.yield(.failed(code: err, what: "register"))
        }
    }

    // MARK: Browsing

    public func startBrowsing() {
        queue.async { [self] in
            guard browseRef == nil else { return }
            let ctx = Unmanaged.passRetained(Callback(owner: self, name: ""))
            var ref: DNSServiceRef?
            let err = DNSServiceBrowse(&ref, 0, 0, Discovery.serviceType, nil, { _, flags, ifIndex, err, name, _, _, ctx in
                guard let ctx, let name else { return }
                let cb = Unmanaged<Callback>.fromOpaque(ctx).takeUnretainedValue()
                cb.owner?.browseReply(flags: flags, ifIndex: ifIndex, err: err, name: String(cString: name))
            }, ctx.toOpaque())
            guard err == kDNSServiceErr_NoError, let ref else {
                ctx.release()
                continuation.yield(.failed(code: err, what: "browse"))
                return
            }
            DNSServiceSetDispatchQueue(ref, queue)
            browseRef = ref
            browseContext = ctx
        }
    }

    public func stopBrowsing() {
        queue.sync {
            if let b = browseRef { DNSServiceRefDeallocate(b); browseRef = nil }
            browseContext?.release(); browseContext = nil
            for i in instances.values { i.cancelAll() }
            instances = [:]
        }
    }

    /// Re-run resolution for a peer, e.g. after its connection dropped.
    public func refresh(_ ident: ConnectID) {
        queue.async { [self] in
            guard let inst = instances[ident.rawValue] else { return }
            inst.cancelAll()
            startResolve(ident.rawValue, inst)
        }
    }

    /// The latest known record for a peer, if it is currently visible.
    public func current(_ ident: ConnectID) -> DiscoveredService? {
        queue.sync { instances[ident.rawValue]?.service }
    }

    private func browseReply(flags: DNSServiceFlags, ifIndex: UInt32, err: DNSServiceErrorType, name: String) {
        guard err == kDNSServiceErr_NoError else {
            continuation.yield(.failed(code: err, what: "browse"))
            return
        }
        if ConnectID(rawValue: name) == selfIdent { return }
        if flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0 {
            let inst = instances[name] ?? {
                let i = Instance(ident: ConnectID(rawValue: name))
                instances[name] = i
                return i
            }()
            inst.interfaces.insert(ifIndex)
            if inst.resolve == nil { startResolve(name, inst) }
        } else if let inst = instances[name] {
            inst.interfaces.remove(ifIndex)
            if inst.interfaces.isEmpty {
                inst.cancelAll()
                instances[name] = nil
                continuation.yield(.removed(ConnectID(rawValue: name)))
            }
        }
    }

    private func startResolve(_ name: String, _ inst: Instance) {
        let ctx = Unmanaged.passRetained(Callback(owner: self, name: name))
        var ref: DNSServiceRef?
        let err = DNSServiceResolve(&ref, 0, 0, name, Discovery.serviceType, Discovery.domain, { _, _, _, err, _, host, port, txtLen, txt, ctx in
            guard let ctx else { return }
            let cb = Unmanaged<Callback>.fromOpaque(ctx).takeUnretainedValue()
            let txtBytes = txt.map { Array(UnsafeBufferPointer(start: $0, count: Int(txtLen))) } ?? []
            cb.owner?.resolveReply(name: cb.name, err: err, host: host.map { String(cString: $0) },
                                   port: UInt16(bigEndian: port), txt: txtBytes)
        }, ctx.toOpaque())
        guard err == kDNSServiceErr_NoError, let ref else {
            ctx.release()
            return
        }
        DNSServiceSetDispatchQueue(ref, queue)
        inst.resolve = ref
        inst.resolveContext = ctx
    }

    private func resolveReply(name: String, err: DNSServiceErrorType, host: String?, port: UInt16, txt: [UInt8]) {
        guard err == kDNSServiceErr_NoError, let inst = instances[name] else { return }
        Self.read(Self.parseTXT(txt), host: host, port: port, into: &inst.service)
        if let host, host != inst.target {
            inst.target = host
            inst.service.addresses = []
            startAddressQuery(name, inst, host: host)
        }
        emit(inst)
    }

    private func startAddressQuery(_ name: String, _ inst: Instance, host: String) {
        inst.cancelAddr()
        let ctx = Unmanaged.passRetained(Callback(owner: self, name: name))
        var ref: DNSServiceRef?
        let err = DNSServiceGetAddrInfo(&ref, 0, 0, DNSServiceProtocol(kDNSServiceProtocol_IPv4 | kDNSServiceProtocol_IPv6), host, { _, flags, _, err, _, sa, _, ctx in
            guard let ctx else { return }
            let cb = Unmanaged<Callback>.fromOpaque(ctx).takeUnretainedValue()
            var ip: IPAddress?
            if let sa, err == kDNSServiceErr_NoError {
                if Int32(sa.pointee.sa_family) == AF_INET {
                    ip = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { p in
                        var a = p.pointee.sin_addr
                        return IPAddress(bytes: withUnsafeBytes(of: &a) { Array($0) })
                    }
                } else if Int32(sa.pointee.sa_family) == AF_INET6 {
                    ip = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { p in
                        var a = p.pointee.sin6_addr
                        return IPAddress(bytes: withUnsafeBytes(of: &a) { Array($0) })
                    }
                }
            }
            cb.owner?.addressReply(name: cb.name, added: flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0, address: ip)
        }, ctx.toOpaque())
        guard err == kDNSServiceErr_NoError, let ref else {
            ctx.release()
            return
        }
        DNSServiceSetDispatchQueue(ref, queue)
        inst.addrQuery = ref
        inst.addrContext = ctx
    }

    private func addressReply(name: String, added: Bool, address: IPAddress?) {
        guard let inst = instances[name], let address else { return }
        // Link-local addresses need a zone to be dialable and never match a certificate SAN.
        if address.isLinkLocal || address.isLoopback { return }
        var list = inst.service.addresses
        if added {
            if !list.contains(address) { list.append(address) }
        } else {
            list.removeAll { $0 == address }
        }
        guard list != inst.service.addresses else { return }
        inst.service.addresses = list
        emit(inst)
    }

    private func emit(_ inst: Instance) {
        continuation.yield(.updated(inst.service))
    }

    /// What a resolved record says: its TXT fields, SRV target and port.
    static func read(_ fields: [String: String], host: String?, port: UInt16, into s: inout DiscoveredService) {
        s.hostname = fields["hostname"]
        s.isFlush = fields["type"] == "flush"
        // Both keys or neither: a record carrying only one is treated as legacy, as peers do.
        if let v = fields["api-version"], let p = fields["auth-port"], let port = UInt16(p) {
            s.apiVersion = v
            s.authPort = port
        } else {
            s.apiVersion = "1"
            s.authPort = 0
        }
        s.port = port
        s.deviceKind = fields["device-type"].flatMap(DeviceKind.init(token:))
        s.target = host.flatMap { $0.utf8.count <= 255 ? $0 : nil }
    }

    static func parseTXT(_ bytes: [UInt8]) -> [String: String] {
        var result: [String: String] = [:]
        var i = 0
        while i < bytes.count {
            let length = Int(bytes[i]); i += 1
            let end = min(bytes.count, i + length)
            let entry = bytes[i..<end]
            i = end
            guard !entry.isEmpty else { continue }
            // The key ends at the first "=" byte (RFC 6763 §6.4), looked for in the bytes: as a
            // Character, an "=" followed by a combining mark is not "=".
            let key: String, value: String
            if let eq = entry.firstIndex(of: UInt8(ascii: "=")) {
                key = String(decoding: entry[..<eq], as: UTF8.self)
                value = String(decoding: entry[(eq + 1)...], as: UTF8.self)
            } else {
                key = String(decoding: entry, as: UTF8.self)
                value = ""
            }
            // RFC 6763 §6.4: only the first occurrence of a key counts.
            if result[key] == nil { result[key] = value }
        }
        return result
    }
}
