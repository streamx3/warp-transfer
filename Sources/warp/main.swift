// SPDX-License-Identifier: MPL-2.0
//
// warp: command-line front end to WarpCore, for testing and headless machines.
// Third-party and Warpinator-compatible; not affiliated with Linux Mint.

import ArgumentParser
import Foundation
import WarpCore

@main
struct Warp: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "warp",
        abstract: "Send and receive files with Warpinator-compatible devices on the local network.",
        discussion: "Third-party implementation; not affiliated with Linux Mint or the Warpinator developers.",
        subcommands: [Run.self, Send.self, Text.self, Note.self, Peers.self, Cert.self, Identity.self],
        defaultSubcommand: Run.self)

    /// ArgumentParser's own `main()`, except for how an error a command throws is printed.
    /// ArgumentParser prints those on stderr as they are, and they can carry a peer's text: a
    /// gRPC status message from the unauthenticated registration server `cert` asks, or from
    /// the peer `text` sends to. So they go through `TerminalText`, like every other line this
    /// tool prints. Mistakes in the command line itself are the user's own text and print as
    /// ArgumentParser formats them, help included.
    static func main() async {
        let command: any ParsableCommand
        do {
            command = try parseAsRoot()
        } catch {
            exit(withError: error)
        }
        do {
            if var asyncCommand = command as? any AsyncParsableCommand {
                try await asyncCommand.run()
            } else {
                var syncCommand = command
                try syncCommand.run()
            }
        } catch {
            // A clean exit is ArgumentParser's own text: `warp --help` parses to a help command
            // whose run() throws it. Printed as it is, on stdout; sanitizing it escaped every
            // line break.
            if exitCode(for: error) == .success { exit(withError: error) }
            let message = fullMessage(for: error)
            if !message.isEmpty {
                FileHandle.standardError.write(Data((TerminalText.sanitized(message) + "\n").utf8))
            }
            Foundation.exit(exitCode(for: error).rawValue)
        }
    }
}

struct Common: ParsableArguments {
    @Option(help: "Group code. Defaults to $WARP_GROUP_CODE, then the insecure default.")
    var groupCode: String?

    @Option(help: "Name shown to other devices.")
    var name: String?

    @Option(help: "TLS service port.")
    var port: UInt16 = 42000

    @Option(help: "Certificate/registration port.")
    var authPort: UInt16 = 42001

    @Option(help: "Folder for received files.")
    var dir: String?

    @Flag(help: "Do not announce or browse with DNS-SD; use --connect instead.")
    var noDiscovery = false

    @Option(help: "Register with a device by address (ip or ip:authPort). Repeatable.")
    var connect: [String] = []

    @Flag(help: "Do not ask peers for compression.")
    var noCompression = false

    @Flag(name: .shortAndLong, help: "Print protocol diagnostics.")
    var verbose = false

    var resolvedCode: String {
        groupCode ?? ProcessInfo.processInfo.environment["WARP_GROUP_CODE"] ?? GroupKey.insecureDefaultCode
    }

    func makeConfiguration(autoAccept: Bool = false, overwrite: Bool = false) -> WarpConfiguration {
        let downloads = dir.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads/warp")
        return WarpConfiguration(groupCode: resolvedCode, displayName: name ?? NSFullUserName(),
                                 port: port, authPort: authPort, downloadDirectory: downloads,
                                 autoAccept: autoAccept, overwriteExisting: overwrite,
                                 preferCompression: !noCompression, useDiscovery: !noDiscovery)
    }

    func makeSession(autoAccept: Bool = false, overwrite: Bool = false) -> WarpSession {
        WarpSession(configuration: makeConfiguration(autoAccept: autoAccept, overwrite: overwrite),
                    store: DefaultsStateStore(defaults: UserDefaults(suiteName: "com.streamx3.warpcore.cli") ?? .standard))
    }
}

func stamp() -> String {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss"
    return f.string(from: Date())
}

func describe(_ s: PeerState) -> String {
    switch s {
    case .connecting: "connecting"
    case .awaitingDuplex: "waiting for it to connect back"
    case .online: "online"
    case .unreachable(let why): "unreachable (\(why))"
    case .wrongGroupCode: "different group code"
    case .offline: "offline"
    }
}

func describe(_ s: TransferState) -> String {
    switch s {
    case .calculating: "preparing"
    case .waitingForPermission: "waiting for approval"
    case .transferring: "transferring"
    case .finished: "finished"
    case .finishedWithWarning(let w): "finished with warning: \(w)"
    case .cancelledBySender: "cancelled by sender"
    case .cancelledByReceiver: "declined"
    case .stoppedBySender: "stopped by sender"
    case .stoppedByReceiver: "stopped by receiver"
    case .failed(let w): "failed: \(w)"
    }
}

func bytes(_ n: UInt64) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(clamping: n), countStyle: .file)
}

/// Prints one line. Every line this tool prints goes through here or through
/// `TerminalText.sanitized` field by field: names, paths, messages, addresses and error texts
/// come from peers, and their control characters must not reach the terminal.
func say(_ line: String) {
    print(TerminalText.sanitized(line))
}

/// Prints the events that matter on a terminal.
func printEvent(_ e: WarpEvent, verbose: Bool) {
    switch e {
    case .status(let s): say("[\(stamp())] service: \(s)")
    case .peer(let p): say("[\(stamp())] \(p.title) [\(p.address ?? "?")]: \(describe(p.state))")
    case .peerRemoved(let id): say("[\(stamp())] gone: \(id)")
    case .transfer(let t):
        let arrow = t.direction == .outgoing ? "→" : "←"
        if t.state == .transferring {
            if verbose {
                say("[\(stamp())] \(arrow) \(t.title): \(bytes(t.bytesTransferred)) / \(bytes(t.totalBytes))")
            }
        } else {
            say("[\(stamp())] \(arrow) \(t.title) (\(t.peerName)): \(describe(t.state))")
            for u in t.savedItems { say("    saved \(u.path)") }
        }
    case .transferRemoved: break
    case .text(let n): say("[\(stamp())] \(n.direction == .incoming ? "message from" : "message to") \(n.peer): \(n.text)")
    case .log(let l): if verbose { say("[\(stamp())] · \(l)") }
    }
    fflush(stdout)
}

extension Warp {
    struct Run: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Stay online and receive. Offers are accepted only with --accept (never with the default group code).")

        @OptionGroup var common: Common

        @Flag(help: "Accept every incoming offer.")
        var accept = false

        @Flag(help: "Replace existing files instead of saving under a new name.")
        var overwrite = false

        func run() async throws {
            let session = common.makeSession(autoAccept: accept, overwrite: overwrite)
            say("warp \(session.connectID): third-party, Warpinator-compatible. Ctrl-C to quit.")
            if common.resolvedCode == GroupKey.insecureDefaultCode {
                say("warning: default group code in use; anyone on the network can talk to this device.")
            }
            await session.start()
            for target in common.connect {
                do { try await session.connect(toAddress: target) } catch { say("connect \(target): \(error.localizedDescription)") }
            }
            for await e in session.events { printEvent(e, verbose: common.verbose) }
        }
    }

    struct Send: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Send files or folders to one device, then exit.")

        @OptionGroup var common: Common

        @Option(help: "Recipient: part of its name or host name, its identifier, or its IP address.")
        var to: String

        @Option(help: "Seconds to wait for the device to come online.")
        var wait: Double = 30

        @Argument(help: "Files and folders to send.")
        var paths: [String]

        func run() async throws {
            let urls = paths.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            let session = common.makeSession()
            await session.start()
            let hostPart = to.hasPrefix("[") ? to : String(to.split(separator: ":").first ?? "")
            if IPAddress(hostPart) != nil {
                do { try await session.connect(toAddress: to) } catch { say("connect \(to): \(error.localizedDescription)") }
            }
            for target in common.connect { try? await session.connect(toAddress: target) }

            let verbose = common.verbose
            let printer = Task { for await e in session.events { printEvent(e, verbose: verbose) } }
            defer { printer.cancel() }

            let deadline = Date().addingTimeInterval(wait)
            var target: PeerSnapshot?
            while target == nil {
                target = await session.peers().first { matches($0) && $0.state == .online }
                if target == nil {
                    if Date() > deadline {
                        say("no online device matching \"\(to)\"")
                        throw ExitCode(3)
                    }
                    try await Task.sleep(for: .milliseconds(250))
                }
            }
            let id: TransferID
            do {
                id = try await session.send(urls, to: target!.id)
            } catch {
                say("send failed: \(error.localizedDescription)")
                throw ExitCode(2)
            }
            while true {
                try await Task.sleep(for: .milliseconds(250))
                guard let t = await session.transfers().first(where: { $0.id == id }) else { throw ExitCode(1) }
                // Finished once the receiver's TCP stack has it all; stop() then gives the
                // receiving app a moment to read it (`deliverySettle`) before it hangs up.
                if !t.state.isActive {
                    await session.stop()
                    if t.state != .finished { throw ExitCode(1) }
                    return
                }
            }
        }

        func matches(_ p: PeerSnapshot) -> Bool {
            let needle = to.lowercased()
            let host = to.hasPrefix("[") ? to : String(to.split(separator: ":").first ?? "")
            return p.id.rawValue.lowercased() == needle || p.title.lowercased().contains(needle)
                || p.hostname.lowercased().contains(needle) || p.address == host
        }
    }

    struct Text: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Send a text message to one device, then exit.")

        @OptionGroup var common: Common

        @Option(help: "Recipient: part of its name or host name, its identifier, or its IP address.")
        var to: String

        @Option(help: "Seconds to wait for the device to come online.")
        var wait: Double = 30

        @Argument(help: "The message.")
        var message: String

        func validate() throws {
            if message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw ValidationError("The message is empty.")
            }
        }

        func run() async throws {
            let session = common.makeSession()
            await session.start()
            let hostPart = to.hasPrefix("[") ? to : String(to.split(separator: ":").first ?? "")
            if IPAddress(hostPart) != nil { try? await session.connect(toAddress: to) }
            let verbose = common.verbose
            let printer = Task { for await e in session.events { printEvent(e, verbose: verbose) } }
            defer { printer.cancel() }
            let deadline = Date().addingTimeInterval(wait)
            while Date() < deadline {
                let needle = to.lowercased()
                if let p = await session.peers().first(where: {
                    $0.state == .online && ($0.id.rawValue.lowercased() == needle || $0.title.lowercased().contains(needle)
                        || $0.hostname.lowercased().contains(needle) || $0.address == hostPart)
                }) {
                    if !p.acceptsText { say("note: \(p.title) does not advertise text messages") }
                    try await session.sendText(message, to: p.id)
                    try await Task.sleep(for: .milliseconds(300))
                    await session.stop()
                    return
                }
                try await Task.sleep(for: .milliseconds(250))
            }
            say("no online device matching \"\(to)\"")
            throw ExitCode(3)
        }
    }

    /// What the iOS share sheet does: one message with no session of its own, under an
    /// identity the receiver must already know.
    struct Note: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Send one message without starting a session, as a known identity, then exit.",
            discussion: """
                The receiver keeps the message only if it knows the identity: upstream since its last \
                start, this core only while connected to it. Nothing is announced or listened on.
                """)

        @Option(help: "Group code. Defaults to $WARP_GROUP_CODE, then the insecure default.")
        var groupCode: String?

        @Option(help: "IP address of the device.")
        var to: String

        @Option(help: "The device's TLS service port.")
        var port: UInt16 = 42000

        @Option(help: "The device's certificate/registration port.")
        var authPort: UInt16 = 42001

        @Option(name: .customLong("as"), help: "Identifier to send as. Defaults to this machine's stored one.")
        var ident: String?

        @Option(help: "Host name the device's certificate must carry.")
        var expectHost: String?

        @Option(help: "Seconds before giving up.")
        var timeout: Double = 5

        @Argument(help: "The message.")
        var message: String

        func validate() throws {
            if message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw ValidationError("The message is empty.")
            }
            if !(timeout > 0 && timeout <= 60) { throw ValidationError("--timeout must be between 0 and 60 seconds.") }
        }

        func run() async throws {
            // Read only: an identity is never made here, since the receiver would not know it.
            let store = DefaultsStateStore(defaults: UserDefaults(suiteName: "com.streamx3.warpcore.cli") ?? .standard)
            guard let id = ident.map(ConnectID.init(rawValue:)) ?? store.loadConnectID() else {
                say("No stored identifier. Run `warp run` once, or pass --as.")
                throw ExitCode(2)
            }
            let code = groupCode ?? ProcessInfo.processInfo.environment["WARP_GROUP_CODE"] ?? GroupKey.insecureDefaultCode
            let target = DirectNote.Target(address: to, port: port, authPort: authPort, apiVersion: "2", hostname: expectHost)
            let started = ContinuousClock.now
            do {
                try await DirectNote.send(message, as: id, to: target, groupCode: code, timeout: .seconds(timeout))
                say("sent as \(id) in \(ContinuousClock.now - started)")
            } catch {
                say("not sent: \(error.localizedDescription)")
                say(error.mayHaveArrived ? "it may have arrived" : "nothing was kept")
                throw ExitCode(error.mayHaveArrived ? 5 : 1)
            }
        }
    }

    struct Peers: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List devices found within a few seconds.")

        @OptionGroup var common: Common

        @Option(help: "Seconds to listen.")
        var wait: Double = 12

        func run() async throws {
            let session = common.makeSession()
            await session.start()
            let verbose = common.verbose
            let printer = Task { for await e in session.events where verbose { printEvent(e, verbose: true) } }
            try await Task.sleep(for: .seconds(wait))
            let list = await session.peers()
            printer.cancel()
            if list.isEmpty { say("No devices found.") }
            for p in list {
                // Fields sanitized one by one, so the tabs between them survive.
                let fields = [p.title, p.hostname, p.address ?? "?", "api \(p.apiVersion)", describe(p.state), "\(p.id)"]
                print(fields.map(TerminalText.sanitized).joined(separator: "\t"))
            }
            await session.stop()
        }
    }

    struct Cert: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Fetch and open a device's certificate (checks the group code).")

        @OptionGroup var common: Common

        @Argument(help: "IP address of the device.")
        var address: String

        @Flag(help: "Print the PEM too.")
        var pem = false

        func run() async throws {
            do {
                let c = try await WarpProbe.certificate(at: address, authPort: common.authPort, groupCode: common.resolvedCode)
                say("subject:   \(c.subject)")
                say("addresses: \(c.addresses.joined(separator: ", "))\(c.sanIsCritical ? "  (critical)" : "")")
                say("valid:     \(c.notBefore) – \(c.notAfter)")
                // The PEM is the device's own text: line by line, so only its line breaks survive.
                if pem { for line in c.pem.split(whereSeparator: \.isNewline) { say(String(line)) } }
            } catch WarpError.wrongGroupCode {
                say("The certificate did not open: the device uses a different group code.")
                throw ExitCode(4)
            }
        }
    }

    struct Identity: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show this machine's identifier and addresses.")

        func run() async throws {
            let store = DefaultsStateStore(defaults: UserDefaults(suiteName: "com.streamx3.warpcore.cli") ?? .standard)
            let id = store.loadConnectID() ?? {
                let fresh = ConnectID.generate(hostname: HostName.current())
                store.saveConnectID(fresh)
                return fresh
            }()
            say("identifier: \(id)")
            say("host name:  \(HostName.current())")
            for a in NetworkInterfaces.usableAddresses() {
                say("address:    \(a.address)/\(a.prefixLength) on \(a.interface)")
            }
        }
    }
}
