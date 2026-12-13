// SPDX-License-Identifier: MPL-2.0

import Foundation
import Synchronization
import Testing
@testable import WarpCore

/// Local network only by default: which interfaces count as what, which addresses each scope
/// keeps, and how a dial is routed.
struct NetworkScopeTests {
    @Test(arguments: [
        ("en0", InterfaceClass.local), ("en12", .local), ("bridge100", .local), ("bridge0", .local),
        ("utun0", .vpn), ("utun7", .vpn), ("ipsec0", .vpn), ("ppp0", .vpn), ("tun3", .vpn),
        ("tap0", .vpn), ("wg0", .vpn), ("feth1", .vpn),
        ("pdp_ip0", .carrier), ("pdp_ip3", .carrier),
        ("lo0", .never), ("awdl0", .never), ("llw0", .never), ("anpi0", .never), ("ap1", .never),
        ("gif0", .never), ("stf0", .never), ("XHC20", .never), ("vmenet0", .never), ("", .never),
    ])
    func classification(name: String, expected: InterfaceClass) {
        #expect(InterfaceClass.of(name) == expected)
    }

    @Test func eachClassIsAllowedOnlyByItsOwnScope() {
        #expect(InterfaceClass.local.isAllowed(in: .local))
        #expect(!InterfaceClass.vpn.isAllowed(in: .local))
        #expect(!InterfaceClass.carrier.isAllowed(in: .local))
        #expect(InterfaceClass.vpn.isAllowed(in: [.local, .vpn]))
        #expect(!InterfaceClass.carrier.isAllowed(in: [.local, .vpn]))
        #expect(InterfaceClass.carrier.isAllowed(in: [.local, .carrier]))
        #expect(!InterfaceClass.never.isAllowed(in: [.local, .vpn, .carrier]))
    }

    static func address(_ interface: String, _ ip: String, _ prefix: Int, index: UInt32) -> LocalAddress {
        LocalAddress(interface: interface, address: IPAddress(ip)!, prefixLength: prefix, index: index)
    }

    /// An iPhone on Wi-Fi with cellular data, a VPN and Personal Hotspot clients.
    static let phone: [LocalAddress] = [
        address("pdp_ip0", "10.120.4.7", 32, index: 3),
        address("utun4", "100.64.0.9", 32, index: 9),
        address("en0", "192.168.1.20", 24, index: 11),
        address("en0", "fd00::20", 64, index: 11),
        address("bridge100", "172.20.10.1", 28, index: 14),
        address("ap1", "192.168.50.1", 24, index: 15),
        address("awdl0", "fd77::1", 64, index: 16),
    ]

    @Test func localScopeKeepsWiFiAndBridgesOnly() {
        let picked = NetworkInterfaces.select(Self.phone, scope: .local)
        #expect(picked.map(\.address.description) == ["172.20.10.1", "192.168.1.20", "fd00::20"])
    }

    @Test func vpnAndCarrierOnlyWhenAllowed() {
        let vpn = NetworkInterfaces.select(Self.phone, scope: [.local, .vpn]).map(\.interface)
        #expect(vpn.contains("utun4") && !vpn.contains("pdp_ip0"))
        let carrier = NetworkInterfaces.select(Self.phone, scope: [.local, .carrier]).map(\.interface)
        #expect(carrier.contains("pdp_ip0") && !carrier.contains("utun4"))
        let all = NetworkInterfaces.select(Self.phone, scope: [.local, .vpn, .carrier]).map(\.interface)
        #expect(!all.contains("ap1") && !all.contains("awdl0"))
        #expect(NetworkInterfaces.select(Self.phone, scope: []).isEmpty)
    }

    @Test func configurationIsLocalOnlyByDefault() {
        let config = WarpConfiguration(groupCode: "SomeGroup", displayName: "Test",
                                       downloadDirectory: FileManager.default.temporaryDirectory)
        #expect(config.networkScope == .local)
        #expect(config.allowedNetworkScope == .local)
    }

    @Test func theDefaultGroupCodeKeepsTheSessionLocal() {
        var config = WarpConfiguration(groupCode: GroupKey.insecureDefaultCode, displayName: "Test",
                                       downloadDirectory: FileManager.default.temporaryDirectory,
                                       networkScope: [.local, .vpn, .carrier])
        #expect(config.allowedNetworkScope == .local)
        config.groupCode = "SomeGroup"
        #expect(config.allowedNetworkScope == [.local, .vpn, .carrier])
        let target = DirectNote.Target(address: "192.168.1.5", port: 42000, authPort: 42001, apiVersion: "2",
                                       networkScope: [.local, .vpn])
        #expect(target.scope(with: GroupKey(code: GroupKey.insecureDefaultCode)) == .local)
        #expect(target.scope(with: GroupKey(code: "SomeGroup")) == [.local, .vpn])
    }

    @Test func dialRoutes() throws {
        typealias N = NetworkInterfaces
        func route(_ ip: String, _ scope: NetworkScope = .local, via source: String? = nil) throws -> N.Route {
            try N.route(to: IPAddress(ip)!, scope: scope, among: Self.phone, routedSource: source.flatMap(IPAddress.init))
        }
        // Loopback never leaves the device.
        #expect(try route("127.0.0.1") == .unbound)
        // On-link: the interface whose subnet it is on, whatever the system routes.
        #expect(try route("192.168.1.54", via: "100.64.0.9") == .interface(11))
        #expect(try route("172.20.10.3") == .interface(14))
        #expect(try route("fd00::54") == .interface(11))
        // Routed through an allowed interface (a LAN subnet behind the router).
        #expect(try route("10.9.0.5", via: "192.168.1.20") == .interface(11))
        // Routed into the VPN or cellular, which is not allowed: refused.
        #expect(throws: OutsideNetworkScope.self) { try route("10.9.0.5", via: "100.64.0.9") }
        #expect(throws: OutsideNetworkScope.self) { try route("8.8.8.8", via: "10.120.4.7") }
        #expect(throws: OutsideNetworkScope.self) { try route("8.8.8.8") }
        // The soft AP's own subnet is never used.
        #expect(throws: OutsideNetworkScope.self) { try route("192.168.50.7", via: "192.168.50.1") }
        // Allowed once the user turned it on.
        #expect(try route("100.64.0.12", [.local, .vpn], via: "100.64.0.9") == .interface(9))
        #expect(try route("8.8.8.8", [.local, .carrier], via: "10.120.4.7") == .interface(3))
    }

    /// A session with no test override listens on this machine's local addresses only: not on
    /// loopback, and not on every address. (Without a local network here it listens nowhere.)
    @Test func sessionListensOnLocalAddressesOnly() async throws {
        let port = LoopbackTests.takePortPair()
        let downloads = FileManager.default.temporaryDirectory.appendingPathComponent("warptransfer-scope-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: downloads) }
        let config = WarpConfiguration(groupCode: "ScopeGroup", displayName: "Scope", userName: "scope", hostname: "scope",
                                       port: port, authPort: port + 1, downloadDirectory: downloads, useDiscovery: false)
        let session = WarpSession(configuration: config, store: EphemeralStateStore())
        await session.start()
        guard case .running(let addresses) = await session.status else {
            Issue.record("not running: \(await session.status)")
            return
        }
        let local = NetworkInterfaces.usableAddresses()
        #expect(Set(addresses) == Set(local.map(\.address.description)))
        #expect(!Self.accepts("127.0.0.1", port))
        #expect(!Self.accepts("127.0.0.1", port + 1))
        if let v4 = local.first(where: \.address.isV4) {
            #expect(Self.accepts(v4.address.description, port))
            #expect(Self.accepts(v4.address.description, port + 1))
        }
        await session.stop()
    }

    /// On Wi-Fi and the like only IPv4 and unique local IPv6 are listened on: a global or
    /// temporary IPv6 address there may be reachable from the internet. VPN and carrier
    /// interfaces, which the user allowed knowingly, keep every address.
    @Test func globalIPv6OnLocalInterfacesIsNotListenedOn() {
        let list = Self.phone + [
            Self.address("en0", "2a02:1234:5678:9a00::20", 64, index: 11),
            Self.address("bridge100", "2a02:1234:5678:9a01::1", 64, index: 14),
            Self.address("pdp_ip0", "2a00:aaaa::7", 64, index: 3),
            Self.address("utun4", "2001:db8:42::9", 64, index: 9),
        ]
        let listenable = { (scope: NetworkScope) in
            NetworkInterfaces.select(list, scope: scope).filter(NetworkInterfaces.isListenable).map(\.address.description)
        }
        #expect(listenable(.local) == ["172.20.10.1", "192.168.1.20", "fd00::20"])
        let all = listenable([.local, .vpn, .carrier])
        #expect(all.contains("2a00:aaaa::7") && all.contains("2001:db8:42::9"))
        #expect(!all.contains("2a02:1234:5678:9a00::20") && !all.contains("2a02:1234:5678:9a01::1"))
        #expect(!NetworkInterfaces.usableAddresses().contains { !NetworkInterfaces.isListenable($0) })
    }

    @Test func onlyAnAddressOfThisDeviceCanBeBound() throws {
        #expect(NetworkInterfaces.canBind(try #require(IPAddress("127.0.0.1")), index: 0))
        #expect(!NetworkInterfaces.canBind(try #require(IPAddress("192.0.2.1")), index: 0))
        #expect(!NetworkInterfaces.canBind(try #require(IPAddress("2001:db8::1")), index: 0))
    }

    /// An address that cannot be bound (gone since it was listed, or an IPv6 one not usable) costs
    /// its own listeners only: the session runs, and a network change with the same addresses
    /// restarts nothing while it still cannot be bound.
    @Test func anAddressThatCannotBeBoundDoesNotFailTheStart() async throws {
        let port = LoopbackTests.takePortPair()
        let downloads = FileManager.default.temporaryDirectory.appendingPathComponent("warptransfer-unbound-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: downloads) }
        let config = WarpConfiguration(groupCode: "ScopeGroup", displayName: "Scope", userName: "scope", hostname: "scope",
                                       port: port, authPort: port + 1, downloadDirectory: downloads, useDiscovery: false,
                                       bindAddress: "192.0.2.1")
        let session = WarpSession(configuration: config, store: EphemeralStateStore())
        let logs = Mutex<[String]>([]), stops = Mutex(0)
        let reader = Task {
            for await event in session.events {
                switch event {
                case .log(let line): logs.withLock { $0.append(line) }
                case .status(.stopped): stops.withLock { $0 += 1 }
                default: break
                }
            }
        }
        defer { reader.cancel() }
        await session.start()
        guard case .running(let addresses) = await session.status else {
            Issue.record("did not run: \(await session.status)")
            return
        }
        let same = addresses.compactMap(IPAddress.init)
        await session.setCurrentAddresses { same }
        await session.restartIfAddressesChanged()
        try await Task.sleep(for: .milliseconds(200))
        #expect(stops.withLock { $0 } == 0)
        #expect(logs.withLock { $0.contains("Not listening on 192.0.2.1 for now: the address cannot be bound.") })
        await session.stop()
    }

    /// Whether a TCP connect to `host`:`port` succeeds.
    static func accepts(_ host: String, _ port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var sin = sockaddr_in()
        sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sin.sin_family = sa_family_t(AF_INET)
        sin.sin_port = port.bigEndian
        inet_pton(AF_INET, host, &sin.sin_addr)
        return withUnsafePointer(to: &sin) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        } == 0
    }

    /// The live table: whatever this machine has, nothing on a disallowed interface is listed.
    @Test func liveAddressesStayInScope() {
        for a in NetworkInterfaces.usableAddresses() {
            #expect(InterfaceClass.of(a.interface) == .local, "\(a.interface) \(a.address)")
            #expect(a.index != 0)
        }
    }
}
