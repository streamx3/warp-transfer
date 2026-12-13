// SPDX-License-Identifier: MPL-2.0

import Foundation
import GRPCCore
import Testing
import WarpWire
@testable import WarpCore

/// What the `warp` CLI does to peer text before it reaches a terminal. Before, every name,
/// path and message was printed raw.
@Suite struct TerminalTextTests {
    @Test(arguments: [
        ("\u{1B}]0;owned\u{7}", "\\u{1B}]0;owned\\u{7}"),         // OSC: retitles the window
        ("\u{1B}[2J\u{1B}[Hok", "\\u{1B}[2J\\u{1B}[Hok"),          // clears the screen
        ("\u{9B}31mred", "\\u{9B}31mred"),                         // C1 CSI, one code point
        ("bad.sh\rgood.txt", "bad.sh\\u{D}good.txt"),              // CR overwrites the line
        ("evil\u{8}\u{8}\u{8}\u{8}nice", "evil\\u{8}\\u{8}\\u{8}\\u{8}nice"),
        ("hi\n[12:00:00] ← fake: finished", "hi\\u{A}[12:00:00] ← fake: finished"),
        ("x\u{7F}\u{0}y\tz", "x\\u{7F}\\u{0}y\\u{9}z"),
        ("invoice\u{202E}fdp.exe", "invoice\\u{202E}fdp.exe"),     // right-to-left override
        ("\u{2067}abc\u{2069}", "\\u{2067}abc\\u{2069}"),          // isolates
        ("a\u{200F}b\u{61C}c", "a\\u{200F}b\\u{61C}c"),
        ("one\u{2028}two\u{2029}", "one\\u{2028}two\\u{2029}"),
    ])
    func controlsAreShownNotObeyed(raw: String, shown: String) {
        #expect(TerminalText.sanitized(raw) == shown)
        #expect(!TerminalText.sanitized(raw).unicodeScalars.contains { $0.value < 0x20 || (0x7F...0x9F).contains($0.value) })
    }

    @Test func ordinaryTextIsKept() {
        for text in ["caf\u{E9} / cafe\u{301}", "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467} family",
                     "\u{645}\u{6CC}\u{200C}\u{62E}\u{648}\u{627}\u{647}\u{645}", "\u{5E9}\u{5DC}\u{5D5}\u{5DD}",
                     "C:\\Users\\x", "~/Downloads/warp/\u{D6}l\u{E7}\u{FC}.txt", ""] {
            #expect(TerminalText.sanitized(text).unicodeScalars.elementsEqual(text.unicodeScalars))
        }
    }

    @Test func nothingUnsafeSurvives() {
        var all = String.UnicodeScalarView()
        all.append(contentsOf: (0...0x3000).compactMap { Unicode.Scalar(UInt32($0)) })
        let out = TerminalText.sanitized(String(all))
        #expect(!out.unicodeScalars.contains(where: TerminalText.isUnsafe))
    }
}

/// A registration server that answers every call with an error carrying terminal controls.
/// It needs no group code: the registration port is plaintext and unauthenticated.
private struct RogueRegistration: WireWarpRegistration.SimpleServiceProtocol {
    static let payload = "\u{1B}]0;PWNED-TITLE\u{7}\u{1B}[2J\u{1B}[H\u{1B}[31mINJECTED\u{1B}[0m\r"
        + "FAKE: certificate OK\n\u{9B}31m"

    func requestCertificate(request: WireCertQuery, context: ServerContext) async throws -> WireSealedCert {
        throw RPCError(code: .unavailable, message: Self.payload)
    }

    func registerService(request: WirePresence, context: ServerContext) async throws -> WirePresence {
        throw RPCError(code: .unavailable, message: Self.payload)
    }
}

/// Runs its jobs on a queue of its own, not on the pool every test shares.
private final class OwnQueueExecutor: TaskExecutor {
    private let queue = DispatchQueue(label: "warptransfer.tests.own-queue", qos: .userInitiated)

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        queue.async { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
    }
}

/// The `warp` binary itself. Errors a command throws were printed by ArgumentParser, raw: the
/// sanitizer covered only what the CLI printed itself.
@Suite struct CommandLineOutputTests {
    /// `swift build` and `swift test` put the tool in the products folder, which holds the test
    /// bundle (and the test bundle a copy of our resources).
    static func warpTool() -> URL? {
        var folder = Bundle.module.bundleURL
        for _ in 0..<5 {
            folder.deleteLastPathComponent()
            let tool = folder.appendingPathComponent("warp")
            var isFolder: ObjCBool = false
            if FileManager.default.fileExists(atPath: tool.path, isDirectory: &isFolder), !isFolder.boolValue,
               FileManager.default.isExecutableFile(atPath: tool.path) {
                return tool
            }
        }
        return nil
    }

    /// Runs `tool` to its end on a thread of its own, rather than holding one of the pool's few
    /// threads while it runs.
    static func run(_ tool: URL, _ arguments: [String]) async throws -> (status: Int32, out: String, err: String) {
        try await withCheckedThrowingContinuation { done in
            Thread.detachNewThread {
                let process = Process()
                process.executableURL = tool
                process.arguments = arguments
                let stderr = Pipe(), stdout = Pipe()
                process.standardError = stderr
                process.standardOutput = stdout
                do { try process.run() } catch { return done.resume(throwing: error) }
                // Both are short: neither pipe fills while the other is read.
                let err = stderr.fileHandleForReading.readDataToEndOfFile()
                let out = stdout.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                done.resume(returning: (process.terminationStatus, String(decoding: out, as: UTF8.self),
                                        String(decoding: err, as: UTF8.self)))
            }
        }
    }

    @Test func errorsFromAPeerAreSanitized() async throws {
        let tool = try #require(Self.warpTool(), "build the warp tool first")

        let transport = PosixServer(address: .ipv4(host: "127.0.0.1", port: 0), transportSecurity: .plaintext)
        let server = GRPCServer(transport: transport, services: [RogueRegistration()])
        // Served on a queue of its own: `warp cert` gives it 5 s, and in a full run the other
        // tests can hold every thread of the shared pool for longer (hdiutil, child processes).
        _ = Task(executorPreference: OwnQueueExecutor()) { try? await server.serve() }
        defer { server.beginGracefulShutdown() }
        let port = try #require(try await transport.listeningAddress.ipv4?.port)

        let (status, _, text) = try await Self.run(tool, ["cert", "127.0.0.1", "--auth-port", "\(port)",
                                                          "--group-code", "SomeGroup"])
        #expect(status != 0)
        #expect(text.contains("PWNED-TITLE"), "the error reached stderr: \(text.debugDescription)")
        // Nothing a terminal obeys, but the line break that ends the message.
        #expect(text.unicodeScalars.filter(TerminalText.isUnsafe) == ["\n"], "\(text.debugDescription)")
        #expect(text.hasSuffix("\n"))
        #expect(text.contains("\\u{1B}]0;PWNED-TITLE"))
    }

    /// Help is ArgumentParser's text: real line breaks on stdout, exit 0. It used to go through
    /// the sanitizer, which printed every line break as "\u{A}".
    @Test(arguments: [["--help"], ["help", "send"], ["send", "--help"]])
    func helpPrintsAsItIs(_ arguments: [String]) async throws {
        let tool = try #require(Self.warpTool(), "build the warp tool first")
        let (status, out, _) = try await Self.run(tool, arguments)

        #expect(status == 0)
        #expect(out.contains("USAGE: warp"), "\(out.debugDescription)")
        #expect(out.split(separator: "\n").count > 3)
        #expect(!out.contains("\\u{A}"))
    }
}
