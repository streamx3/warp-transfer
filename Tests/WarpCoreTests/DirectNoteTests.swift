// SPDX-License-Identifier: MPL-2.0

import Darwin
import Foundation
import GRPCCore
import NIOPosix
import Synchronization
import Testing
import WarpWire
@testable import WarpCore

/// `DirectNote` against loopback sessions: what a share sheet sends with no session of its own.
@Suite(.serialized) struct DirectNoteTests {
    typealias Loopback = LoopbackTests

    static func target(_ port: UInt16, authPort: UInt16? = nil, api: String = "2",
                       hostname: String? = nil) -> DirectNote.Target {
        DirectNote.Target(address: "127.0.0.1", port: port, authPort: authPort ?? port + 1, apiVersion: api,
                          hostname: hostname)
    }

    /// Sends and returns the error, if any.
    static func send(_ text: String = "hello", as ident: ConnectID, to target: DirectNote.Target,
                     code: String = "LoopbackGroup", timeout: Duration = .seconds(5)) async -> DirectNoteError? {
        do {
            try await DirectNote.send(text, as: ident, hostname: "sheet", to: target, groupCode: code, timeout: timeout)
            return nil
        } catch {
            return error
        }
    }

    @Test func deliveredWhenTheReceiverHoldsAChannel() async throws {
        let (a, _, aPort) = try Loopback.makeSession("Alpha")
        let (b, _, bPort) = try Loopback.makeSession("Bravo")
        try await Loopback.connectPair(a, b, bPort: bPort)

        // The host name check ignores case.
        let error = await Self.send("from the sheet", as: b.connectID, to: Self.target(aPort, hostname: "ALPHA"))
        #expect(error == nil)
        let notes = await a.textNotes()
        #expect(notes.count == 1)
        #expect(notes.first?.text == "from the sheet")
        #expect(notes.first?.direction == .incoming)
        #expect(notes.first?.peer == b.connectID)
        // The sender's own session took no part.
        #expect(await b.textNotes().isEmpty)

        await a.stop()
        await b.stop()
    }

    @Test func refusedFromAnUnknownSender() async throws {
        let (a, _, aPort) = try Loopback.makeSession("Charlie")
        await a.start()
        let error = await Self.send(as: ConnectID(rawValue: "NOBODY-00000000000000000001"), to: Self.target(aPort))
        #expect(error == .refused(.unknownSender))
        #expect(error?.mayHaveArrived == false)
        #expect(await a.textNotes().isEmpty)
        await a.stop()
    }

    /// A record alone is not enough: the receiver must hold a channel to the sender, which a
    /// suspended phone app does not have.
    @Test func refusedWhenTheReceiverHasNoChannel() async throws {
        let (a, _, aPort) = try Loopback.makeSession("Delta")
        await a.start()
        let ghost = "GHOST-00000000000000000001"
        let (handle, _) = try await Loopback.preAuthClient(registering: ghost, at: aPort)
        handle.close()
        #expect(await a.peers().contains { $0.id.rawValue == ghost })

        let error = await Self.send(as: ConnectID(rawValue: ghost), to: Self.target(aPort))
        #expect(error == .refused(.notConnected))
        #expect(error?.mayHaveArrived == false)
        #expect(await a.textNotes().isEmpty)
        await a.stop()
    }

    @Test func wrongGroupCode() async throws {
        let (a, _, aPort) = try Loopback.makeSession("Echo")
        let (b, _, bPort) = try Loopback.makeSession("Foxtrot")
        try await Loopback.connectPair(a, b, bPort: bPort)
        let error = await Self.send(as: b.connectID, to: Self.target(aPort), code: "SomeOtherGroup")
        #expect(error == .wrongGroupCode)
        #expect(await a.textNotes().isEmpty)
        await a.stop()
        await b.stop()
    }

    @Test func unreachablePortFailsFast() async throws {
        let port = try Self.freePort()
        let started = ContinuousClock.now
        let error = await Self.send(as: ConnectID(rawValue: "SHEET-1"), to: Self.target(port, authPort: port))
        let elapsed = ContinuousClock.now - started
        guard case .unreachable = error else {
            Issue.record("expected unreachable, got \(String(describing: error))")
            return
        }
        #expect(error?.mayHaveArrived == false)
        #expect(elapsed < .seconds(2))
    }

    /// A v1 peer has no registration port; nothing is dialled.
    @Test func versionOneIsRefusedWithoutIO() async throws {
        let id = ConnectID(rawValue: "SHEET-1")
        var started = ContinuousClock.now
        #expect(await Self.send(as: id, to: Self.target(9, authPort: 9, api: "1")) == .unsupportedVersion("1"))
        #expect(ContinuousClock.now - started < .milliseconds(50))
        started = ContinuousClock.now
        #expect(await Self.send(as: id, to: Self.target(9, authPort: 0)) == .unsupportedVersion("2"))
        #expect(ContinuousClock.now - started < .milliseconds(50))

        #expect(await Self.send("  \n", as: id, to: Self.target(9)) == .invalidRequest("the message is empty"))
        #expect(await Self.send(as: ConnectID(rawValue: ""), to: Self.target(9)) == .invalidRequest("no identity to send as"))
        let badAddress = DirectNote.Target(address: "thinkbook.local", port: 42000, authPort: 42001, apiVersion: "2")
        #expect(await Self.send(as: id, to: badAddress) == .invalidRequest("not a usable address"))
        let noPort = DirectNote.Target(address: "127.0.0.1", port: 0, authPort: 42001, apiVersion: "2")
        #expect(await Self.send(as: id, to: noPort) == .invalidRequest("not a usable address"))
    }

    /// A port that takes the connection and never answers: the deadline ends it, with nothing sent,
    /// and the clients and the thread are gone afterwards.
    @Test func deadlineWhileFetchingTheCertificate() async throws {
        let (fd, port) = try Self.silentListener()
        defer { close(fd) }
        let started = ContinuousClock.now
        let error = await Self.send(as: ConnectID(rawValue: "SHEET-1"), to: Self.target(port, authPort: port),
                                    timeout: .seconds(1))
        let elapsed = ContinuousClock.now - started
        switch error {
        case .timedOut(mayHaveArrived: false), .unreachable: break
        default: Issue.record("expected a timeout with nothing sent, got \(String(describing: error))")
        }
        #expect(elapsed < .milliseconds(2500))
        #expect(await Self.directThreadsSettle(to: 0))
    }

    /// An address that never answers, like a laptop that is asleep or a stale DHCP address. NIO
    /// waits 10 s for such a connect; `send` must still end at its deadline, or at the
    /// certificate budget, with nothing sent and no thread left.
    @Test(arguments: [(Duration.seconds(1), Duration.seconds(1)), (.seconds(4), DirectNote.certificateBudget)])
    func silentAddressEndsInTime(timeout: Duration, expected: Duration) async throws {
        #expect(Self.connectStaysPending(to: Self.silentAddress), "\(Self.silentAddress) answers here; the test covers nothing")
        let target = DirectNote.Target(address: Self.silentAddress, port: 42000, authPort: 42001, apiVersion: "2")
        let started = ContinuousClock.now
        let error = await Self.send(as: ConnectID(rawValue: "SHEET-1"), to: target, timeout: timeout)
        let elapsed = ContinuousClock.now - started
        #expect(error == .timedOut(mayHaveArrived: false))
        #expect(elapsed < expected + .milliseconds(800))
        #expect(await Self.directThreadsSettle(to: 0))
    }

    /// The certificate came, and the TLS port never answers (a firewall that lets only the
    /// registration port through): shutting the link down ends the pending connect at once,
    /// not after the grace period or NIO's 10 s.
    @Test func linkShutdownEndsAPendingConnect() async throws {
        let ip = try #require(IPAddress(Self.silentAddress))
        let identity = try LocalIdentity.generate(hostname: "silent", addresses: [ip])
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let link = try PeerLink(address: ip, port: 42000, certificatePEM: identity.certificatePEM,
                                eventLoopGroup: group, channels: ClientChannels())
        var caller = WireCaller()
        caller.ident = "SHEET-1"
        await #expect(throws: RPCError.self) { try await link.prove(as: caller, timeout: .milliseconds(300)) }
        let started = ContinuousClock.now
        await link.shutdown(grace: .seconds(3))
        #expect(ContinuousClock.now - started < .seconds(1))
        try await group.shutdownGracefully()
    }

    /// A caller that has given up keeps the call from starting: nothing is sent, and it is asked
    /// once per send.
    @Test func callerCanHoldTheCallBack() async throws {
        let (a, _, aPort) = try Loopback.makeSession("Lima")
        let (b, _, bPort) = try Loopback.makeSession("Mike")
        try await Loopback.connectPair(a, b, bPort: bPort)
        let asked = Counter()
        do {
            try await DirectNote.send("held back", as: b.connectID, hostname: "sheet", to: Self.target(aPort),
                                      groupCode: "LoopbackGroup", mayStartCall: { asked.add(); return false })
            Issue.record("sent although the caller said no")
        } catch {
            #expect(error == .timedOut(mayHaveArrived: false))
        }
        #expect(asked.value == 1)
        try await DirectNote.send("let through", as: b.connectID, hostname: "sheet", to: Self.target(aPort),
                                  groupCode: "LoopbackGroup", mayStartCall: { asked.add(); return true })
        #expect(asked.value == 2)
        #expect(await a.textNotes().map(\.text) == ["let through"])
        await a.stop()
        await b.stop()
    }

    /// The certificate must name the host the address was known for: an address handed to another
    /// device of the group is not used.
    @Test func anotherDeviceAtTheAddressIsNotUsed() async throws {
        let (a, _, aPort) = try Loopback.makeSession("Alpha")
        let (b, _, bPort) = try Loopback.makeSession("Golf")
        try await Loopback.connectPair(a, b, bPort: bPort)
        let error = await Self.send(as: b.connectID, to: Self.target(aPort, hostname: "someone-else"))
        #expect(error == .differentDevice(found: "alpha"))
        #expect(error?.mayHaveArrived == false)
        #expect(await a.textNotes().isEmpty)
        await a.stop()
        await b.stop()
    }

    /// Each send makes one event loop thread, and ends it once its connections have closed.
    @Test func leavesNoThreadsBehind() async throws {
        let (a, _, aPort) = try Loopback.makeSession("Hotel")
        let (b, _, bPort) = try Loopback.makeSession("India")
        try await Loopback.connectPair(a, b, bPort: bPort)
        let before = Self.directThreads()
        for i in 0..<5 {
            #expect(await Self.send("note \(i)", as: b.connectID, to: Self.target(aPort, hostname: "hotel")) == nil)
            #expect(await Self.directThreadsSettle(to: before))
        }
        #expect(await a.textNotes().map(\.text) == (0..<5).map { "note \($0)" })
        await a.stop()
        await b.stop()
    }

    @Test(arguments: [
        (RPCError(code: .notFound, message: "unknown sender"), DirectNoteError.refused(.unknownSender), false),
        (RPCError(code: .failedPrecondition, message: "not connected"), .refused(.notConnected), false),
        (RPCError(code: .internalError, message: "Failed to serialize response!"), .refused(.unknownSender), false),
        (RPCError(code: .deadlineExceeded, message: ""), .timedOut(mayHaveArrived: true), true),
        (RPCError(code: .cancelled, message: ""), .timedOut(mayHaveArrived: true), true),
    ])
    func classifiesCallFailures(_ error: RPCError, _ expected: DirectNoteError, _ mayHaveArrived: Bool) {
        let got = DirectNote.callFailure(error)
        #expect(got == expected)
        #expect(got.mayHaveArrived == mayHaveArrived)
    }

    /// Only the receiver's own refusals count as "kept nothing"; everything else is unconfirmed.
    @Test(arguments: [
        RPCError(code: .internalError, message: "Exception calling application"),
        RPCError(code: .unknown, message: "Exception calling application: boom"),
        RPCError(code: .unavailable, message: "connection reset"),
    ])
    func otherCallFailuresAreUnconfirmed(_ error: RPCError) {
        let got = DirectNote.callFailure(error)
        guard case .notConfirmed = got else {
            Issue.record("expected notConfirmed, got \(got)")
            return
        }
        #expect(got.mayHaveArrived)
        #expect(DirectNote.callFailure(CancellationError()) == .timedOut(mayHaveArrived: true))
    }

    @Test func failuresBeforeTheCallAreNeverAmbiguous() {
        #expect(DirectNote.beforeCall(RPCError(code: .deadlineExceeded, message: "")) == .timedOut(mayHaveArrived: false))
        #expect(DirectNote.beforeCall(CancellationError()) == .timedOut(mayHaveArrived: false))
        #expect(DirectNote.beforeCall(RPCError(code: .unavailable, message: "refused")).mayHaveArrived == false)
    }

    @Test func snapshotsCarryThePorts() async throws {
        let (a, _, _) = try Loopback.makeSession("Juliet")
        let (b, _, bPort) = try Loopback.makeSession("Kilo")
        try await Loopback.connectPair(a, b, bPort: bPort)
        let seen = try #require(await a.peers().first { $0.id == b.connectID })
        #expect(seen.port == bPort)
        #expect(seen.authPort == bPort + 1)
        await a.stop()
        await b.stop()
    }

    // MARK: Helpers

    /// Routed to lo0 on macOS but not assigned to it, so a SYN to it is dropped without an
    /// answer, and nothing leaves the machine.
    static let silentAddress = "127.0.0.2"

    final class Counter: Sendable {
        private let count = Mutex(0)
        func add() { count.withLock { $0 += 1 } }
        var value: Int { count.withLock { $0 } }
    }

    /// Whether a TCP connect to `address` is still pending after 300 ms: no answer, not even a
    /// reset.
    static func connectStaysPending(to address: String) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var remote = sockaddr_in()
        remote.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        remote.sin_family = sa_family_t(AF_INET)
        remote.sin_addr.s_addr = inet_addr(address)
        remote.sin_port = UInt16(42001).bigEndian
        let started = withUnsafePointer(to: &remote) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard started != 0, errno == EINPROGRESS else { return false }
        var poller = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        return poll(&poller, 1, 300) == 0
    }

    /// A loopback port nothing listens on.
    static func freePort() throws -> UInt16 {
        let (fd, port) = try bound(listening: false)
        close(fd)
        return port
    }

    /// A loopback socket that listens and never accepts: connections complete in the kernel and
    /// then hear nothing.
    static func silentListener() throws -> (Int32, UInt16) {
        try bound(listening: true)
    }

    private static func bound(listening: Bool) throws -> (Int32, UInt16) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        guard ok, !listening || listen(fd, 8) == 0 else {
            close(fd)
            throw POSIXError(.EADDRINUSE)
        }
        return (fd, UInt16(bigEndian: address.sin_port))
    }

    /// Event loop threads of groups other than NIO's singleton: `DirectNote` makes the only ones.
    static func directThreads() -> Int {
        threadNames().count { $0.hasPrefix("NIO-ELT-") }
    }

    /// Whether the `DirectNote` threads come down to `count` within `limit`. `send` returns as soon
    /// as the outcome is known and closes its connections and its thread in the background.
    static func directThreadsSettle(to count: Int, within limit: Duration = .seconds(3)) async -> Bool {
        let end = ContinuousClock.now + limit
        while ContinuousClock.now < end {
            if directThreads() == count { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return directThreads() == count
    }

    static func threadNames() -> [String] {
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return [] }
        defer {
            for i in 0..<Int(count) { mach_port_deallocate(mach_task_self_, list[i]) }
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: list)),
                          vm_size_t(Int(count) * MemoryLayout<thread_t>.stride))
        }
        var names: [String] = []
        for i in 0..<Int(count) {
            var info = thread_extended_info_data_t()
            var infoCount = mach_msg_type_number_t(MemoryLayout<thread_extended_info_data_t>.size / MemoryLayout<natural_t>.size)
            let status = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(infoCount)) {
                    thread_info(list[i], thread_flavor_t(THREAD_EXTENDED_INFO), $0, &infoCount)
                }
            }
            guard status == KERN_SUCCESS else { continue }
            names.append(withUnsafeBytes(of: info.pth_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) })
        }
        return names
    }
}
