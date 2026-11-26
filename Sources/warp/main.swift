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
        subcommands: [Run.self, Send.self, Text.self, Peers.self, Cert.self, Identity.self],
        defaultSubcommand: Run.self)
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

/// Prints the events that matter on a terminal.
func printEvent(_ e: WarpEvent, verbose: Bool) {
    switch e {
    case .status(let s): print("[\(stamp())] service: \(s)")
    case .peer(let p): print("[\(stamp())] \(p.title) [\(p.address ?? "?")]: \(describe(p.state))")
    case .peerRemoved(let id): print("[\(stamp())] gone: \(id)")
    case .transfer(let t):
        let arrow = t.direction == .outgoing ? "→" : "←"
        if t.state == .transferring {
            if verbose {
                print("[\(stamp())] \(arrow) \(t.title): \(bytes(t.bytesTransferred)) / \(bytes(t.totalBytes))")
            }
        } else {
            print("[\(stamp())] \(arrow) \(t.title) (\(t.peerName)): \(describe(t.state))")
            for u in t.savedItems { print("    saved \(u.path)") }
        }
    case .transferRemoved: break
    case .text(let n): print("[\(stamp())] \(n.direction == .incoming ? "message from" : "message to") \(n.peer): \(n.text)")
    case .log(let l): if verbose { print("[\(stamp())] · \(l)") }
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
            print("warp \(session.connectID): third-party, Warpinator-compatible. Ctrl-C to quit.")
            if common.resolvedCode == GroupKey.insecureDefaultCode {
                print("warning: default group code in use; anyone on the network can talk to this device.")
            }
            await session.start()
            for target in common.connect {
                do { try await session.connect(toAddress: target) } catch { print("connect \(target): \(error.localizedDescription)") }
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
                do { try await session.connect(toAddress: to) } catch { print("connect \(to): \(error.localizedDescription)") }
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
                        print("no online device matching \"\(to)\"")
                        throw ExitCode(3)
                    }
                    try await Task.sleep(for: .milliseconds(250))
                }
            }
            let id: TransferID
            do {
                id = try await session.send(urls, to: target!.id)
            } catch {
                print("send failed: \(error.localizedDescription)")
                throw ExitCode(2)
            }
            while true {
                try await Task.sleep(for: .milliseconds(250))
                guard let t = await session.transfers().first(where: { $0.id == id }) else { throw ExitCode(1) }
                if !t.state.isActive {
                    try await Task.sleep(for: .milliseconds(300))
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
                    if !p.acceptsText { print("note: \(p.title) does not advertise text messages") }
                    try await session.sendText(message, to: p.id)
                    try await Task.sleep(for: .milliseconds(300))
                    await session.stop()
                    return
                }
                try await Task.sleep(for: .milliseconds(250))
            }
            print("no online device matching \"\(to)\"")
            throw ExitCode(3)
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
            if list.isEmpty { print("No devices found.") }
            for p in list {
                print("\(p.title)\t\(p.hostname)\t\(p.address ?? "?")\tapi \(p.apiVersion)\t\(describe(p.state))\t\(p.id)")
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
                print("subject:   \(c.subject)")
                print("addresses: \(c.addresses.joined(separator: ", "))\(c.sanIsCritical ? "  (critical)" : "")")
                print("valid:     \(c.notBefore) – \(c.notAfter)")
                if pem { print(c.pem, terminator: "") }
            } catch WarpError.wrongGroupCode {
                print("The certificate did not open: the device uses a different group code.")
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
            print("identifier: \(id)")
            print("host name:  \(HostName.current())")
            for a in NetworkInterfaces.usableAddresses() {
                print("address:    \(a.address)/\(a.prefixLength) on \(a.interface)")
            }
        }
    }
}
