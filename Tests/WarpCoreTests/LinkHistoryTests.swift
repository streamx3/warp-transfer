// SPDX-License-Identifier: MPL-2.0

import Foundation
import Testing
@testable import WarpCore

/// Passive link measurement (owner, 2026-12-18): finished transfers of at least a second add a
/// sample per device, network and direction; estimates come only from those.
struct LinkHistoryTests {
    private func temporaryHistory() -> LinkHistory {
        let dir = FileManager.default.temporaryDirectory.appending(path: "links-\(UUID().uuidString)")
        return LinkHistory(url: dir.appending(path: LinkHistory.fileName))
    }

    private func sample(_ peer: String = "LAPTOP", network: String = "local 192.168.1.0/24",
                        direction: LinkSample.Direction = .send, bytes: UInt64 = 100_000_000,
                        seconds: Double = 10, compressed: Bool = false, ago: TimeInterval = 60,
                        now: Date) -> LinkSample {
        LinkSample(peer: peer, network: network, direction: direction, bytes: bytes, seconds: seconds,
                   compressed: compressed, date: now.addingTimeInterval(-ago))
    }

    @Test func recordsAndReadsBack() {
        let history = temporaryHistory()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let one = sample(now: now)
        history.record(one)
        history.record(sample("PHONE", direction: .receive, bytes: 5_000_000, seconds: 2.5, now: now))
        #expect(history.samples().count == 2)
        #expect(history.samples().first == one)
    }

    @Test func skipsShortAndEmptyTransfers() {
        let history = temporaryHistory()
        let now = Date()
        history.record(sample(seconds: 0.9, now: now))
        history.record(sample(bytes: 0, now: now))
        #expect(history.samples().isEmpty)
        history.record(sample(seconds: 1, now: now))
        #expect(history.samples().count == 1)
    }

    @Test func estimatesFromTheSameDeviceNetworkAndDirectionOnly() {
        let now = Date()
        let samples = [
            sample(now: now),                                                   // 10 MB/s, the one that counts
            sample("OTHER", bytes: 900_000_000, now: now),                      // another device
            sample(network: "local 10.0.0.0/24", bytes: 900_000_000, now: now), // another network
            sample(direction: .receive, bytes: 900_000_000, now: now),                     // the other direction
        ]
        let rate = LinkHistory.bytesPerSecond(in: samples, peer: "LAPTOP", network: "local 192.168.1.0/24",
                                              direction: .send, now: now)
        #expect(rate == 10_000_000)
        let seconds = LinkHistory.estimate(bytes: 250_000_000, in: samples, peer: "LAPTOP",
                                           network: "local 192.168.1.0/24", direction: .send, now: now)
        #expect(seconds == 25)
    }

    @Test func noHistoryMeansNoEstimate() {
        let now = Date()
        #expect(LinkHistory.estimate(bytes: 1, in: [], peer: "LAPTOP", network: "x", direction: .send, now: now) == nil)
        let old = [sample(ago: LinkHistory.maxAge + 60, now: now)]
        #expect(LinkHistory.bytesPerSecond(in: old, peer: "LAPTOP", network: "local 192.168.1.0/24",
                                           direction: .send, now: now) == nil)
    }

    /// The latest few, weighted by their time: a long transfer counts more than a short one.
    @Test func usesTheLatestSamplesWeightedByTime() {
        let now = Date()
        var samples = (0..<8).map { i in
            // Older ones at 1 MB/s, which the latest five push out.
            sample(bytes: 10_000_000, seconds: 10, ago: Double(1000 - i), now: now)
        }
        samples.append(sample(bytes: 200_000_000, seconds: 10, ago: 5, now: now))   // 20 MB/s
        samples.append(sample(bytes: 10_000_000, seconds: 1, ago: 4, now: now))     // 10 MB/s, short
        let rate = LinkHistory.bytesPerSecond(in: samples, peer: "LAPTOP", network: "local 192.168.1.0/24",
                                              direction: .send, now: now)
        // The latest five: three at 1 MB/s for 10 s each, then 200 MB in 10 s, then 10 MB in 1 s.
        #expect(rate == Double(30_000_000 + 200_000_000 + 10_000_000) / 41)
    }

    @Test func skipsLinesThatDoNotParse() throws {
        let history = temporaryHistory()
        let now = Date()
        history.record(sample(now: now))
        let handle = try FileHandle(forWritingTo: history.url)
        handle.seekToEndOfFile()
        handle.write(Data("{not json\n\n".utf8))
        try handle.close()
        history.record(sample("PHONE", now: now))
        #expect(history.samples().map(\.peer) == ["LAPTOP", "PHONE"])
    }

    /// zlib runs compressible files far faster than the link: an uncompressed share (a video)
    /// uses only uncompressed samples; a compressed one prefers compressed samples and falls
    /// back on uncompressed ones.
    @Test func keepsCompressedAndUncompressedApart() {
        let now = Date()
        let network = "local 192.168.1.0/24"
        let plain = sample(bytes: 200_000_000, seconds: 10, now: now)                     // 20 MB/s
        let zipped = sample(bytes: 3_000_000_000, seconds: 10, compressed: true, now: now) // 300 MB/s
        let both = [plain, zipped]
        #expect(LinkHistory.bytesPerSecond(in: both, peer: "LAPTOP", network: network, direction: .send,
                                           compressed: false, now: now) == 20_000_000)
        #expect(LinkHistory.bytesPerSecond(in: both, peer: "LAPTOP", network: network, direction: .send,
                                           compressed: true, now: now) == 300_000_000)
        // Only uncompressed history: a compressed share falls back on it.
        #expect(LinkHistory.bytesPerSecond(in: [plain], peer: "LAPTOP", network: network, direction: .send,
                                           compressed: true, now: now) == 20_000_000)
        // Only compressed history: an uncompressed share gets no estimate.
        #expect(LinkHistory.bytesPerSecond(in: [zipped], peer: "LAPTOP", network: network, direction: .send,
                                           compressed: false, now: now) == nil)
    }

    /// Lines written before `compressed` existed read as uncompressed.
    @Test func readsLinesWithoutTheCompressedField() throws {
        let history = temporaryHistory()
        try FileManager.default.createDirectory(at: history.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let line = #"{"bytes":1000000,"date":"2026-12-18T01:21:01Z","direction":"receive","network":"n","peer":"P","seconds":2}"#
        try Data((line + "\n").utf8).write(to: history.url)
        #expect(history.samples().first?.compressed == false)
    }

    /// Forget Device: that device's samples go, the others stay.
    @Test func removesOneDevice() {
        let history = temporaryHistory()
        let now = Date()
        history.record(sample("LAPTOP", now: now))
        history.record(sample("PHONE", now: now))
        history.record(sample("LAPTOP", direction: .receive, now: now))
        history.remove(peer: "LAPTOP")
        #expect(history.samples().map(\.peer) == ["PHONE"])
    }

    @Test func compactDropsOldSamples() {
        let history = temporaryHistory()
        let now = Date()
        history.record(sample("OLD", ago: LinkHistory.maxAge + 3600, now: now))
        history.record(sample("NEW", now: now))
        history.compact(now: now)
        #expect(history.samples().map(\.peer) == ["NEW"])
    }

    /// Two processes (here, many tasks) appending at once lose no line and break none.
    @Test func concurrentAppendsStayWhole() async {
        let history = temporaryHistory()
        let now = Date()
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<64 {
                group.addTask { history.record(sample("P\(i)", now: now)) }
            }
        }
        #expect(history.samples().count == 64)
    }

    // MARK: Network key

    private func local(_ interface: String, _ address: String, _ prefix: Int) -> LocalAddress {
        LocalAddress(interface: interface, address: IPAddress(address)!, prefixLength: prefix)
    }

    @Test func keyIsTheSubnetHoldingThePeer() {
        let addresses = [local("en0", "192.168.1.104", 24), local("en0", "fd12:3456:789a:1::5", 64),
                         local("en0", "fd12:3456:789a:1::6", 64), local("bridge100", "192.168.2.1", 24)]
        #expect(NetworkKey.towards(IPAddress("192.168.1.26")!, among: addresses)
                == "local 192.168.1.0/24 fd12:3456:789a:1::/64")
        #expect(NetworkKey.towards(IPAddress("192.168.2.7")!, among: addresses) == "local 192.168.2.0/24")
        // Not on any of our subnets: routed, so no key.
        #expect(NetworkKey.towards(IPAddress("10.0.0.5")!, among: addresses) == nil)
    }

    /// Two homes on 192.168.1.0/24 are told apart by their unique local prefixes; the same home
    /// is the same key whatever this device's own address there.
    @Test func uniqueLocalPrefixSeparatesLookAlikeNetworks() {
        let home = [local("en0", "192.168.1.104", 24), local("en0", "fd00:aaaa:bbbb:1::2", 64)]
        let office = [local("en0", "192.168.1.50", 24), local("en0", "fd00:cccc:dddd:1::9", 64)]
        let homeAgain = [local("en0", "192.168.1.77", 24), local("en0", "fd00:aaaa:bbbb:1::42", 64)]
        let peer = IPAddress("192.168.1.26")!
        #expect(NetworkKey.towards(peer, among: home) != NetworkKey.towards(peer, among: office))
        #expect(NetworkKey.towards(peer, among: home) == NetworkKey.towards(peer, among: homeAgain))
    }
}
