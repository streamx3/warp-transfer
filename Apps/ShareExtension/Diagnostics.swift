// SPDX-License-Identifier: MPL-2.0

import Foundation
import MetricKit
import os
#if DEBUG
import OSLog
import OutboxKit
#endif

/// Logging for the device spikes (vault §18.10, S1 and S3): phases, memory, host lifecycle and
/// MetricKit reports. The extension's memory limit is unpublished, so its footprint is logged at
/// every phase. Read with Console or `log stream --predicate 'subsystem == "com.streamx3.warptransfer.ios.share"'`.
enum Diagnostics {
    static let log = Logger(subsystem: "com.streamx3.warptransfer.ios.share", category: "share")

    /// A phase change, with the process's footprint at that moment.
    static func phase(_ name: String) {
        log.notice("phase \(name, privacy: .public), footprint \(footprintText, privacy: .public)")
        #if DEBUG
        // Synchronously: the extension may be suspended, or ended, as soon as a closing phase returns.
        if ["handed off", "failed", "cancelled", "closed"].contains(where: name.hasPrefix) { saveOwnLog() }
        #endif
    }

    #if DEBUG
    /// Debug builds only: copies everything this process has logged (ours and the system's, such as
    /// the network stack's) to `<App Group>/Library/Caches/Logs/share-<pid>.log` when a share
    /// ends, when the host leaves, and when the sheet goes away mid-send. A device run can then be
    /// read without Console, which needs a person at the Mac:
    /// `xcrun devicectl device copy from --domain-type appGroupDataContainer
    ///  --domain-identifier group.com.streamx3.warptransfer --source Library/Caches/Logs …`.
    /// Synchronous, on the caller's thread: a detached save was lost when the extension was
    /// suspended right after its last phase. Each save rewrites the process's file with the last
    /// 20,000 entries (a 50-file share overflowed 4,000); the newest 20 files are kept.
    static func saveOwnLog() {
        do {
            guard let container = FileManager.default
                .containerURL(forSecurityApplicationGroupIdentifier: AppGroup.identifier) else { return }
            let folder = container.appending(path: "Library/Caches/Logs", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let store = try OSLogStore(scope: .currentProcessIdentifier)
            let stamp = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
            var lines: [String] = []
            for case let entry as OSLogEntryLog in try store.getEntries() {
                lines.append("\(entry.date.formatted(stamp)) \(entry.subsystem) [\(entry.category)] \(entry.composedMessage)")
            }
            let text = lines.suffix(20_000).joined(separator: "\n") + "\n"
            try Data(text.utf8).write(to: folder.appending(path: "share-\(getpid()).log"), options: .atomic)
            let keys: [URLResourceKey] = [.contentModificationDateKey]
            func modified(_ url: URL) -> Date {
                (try? url.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast
            }
            let old = try FileManager.default
                .contentsOfDirectory(at: folder, includingPropertiesForKeys: keys)
                .sorted { modified($0) > modified($1) }
                .dropFirst(20)
            for url in old { try? FileManager.default.removeItem(at: url) }
        } catch {
            log.error("saving the log: \(String(describing: error), privacy: .public)")
        }
    }
    #endif

    /// Time since the process started, for the launch budget (an extension must show its first
    /// frame well under a second). Linking WarpCore made the binary much larger, so it is watched.
    static func sinceLaunch() -> String {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&name, u_int(name.count), &info, &size, nil, 0) == 0 else { return "unknown" }
        let started = info.kp_proc.p_un.__p_starttime
        let seconds = Date().timeIntervalSince1970 - (Double(started.tv_sec) + Double(started.tv_usec) / 1_000_000)
        return String(format: "%.0f ms", seconds * 1000)
    }

    static func hostEvent(_ name: String) {
        log.notice("host \(name, privacy: .public), footprint \(footprintText, privacy: .public)")
        #if DEBUG
        // The host left: the extension may be suspended next.
        if name == ShareModel.HostEvent.didEnterBackground.rawValue { saveOwnLog() }
        #endif
    }

    private static var footprintText: String {
        guard let bytes = physFootprint() else { return "unknown" }
        return String(format: "%.1f MB", Double(bytes) / 1_048_576)
    }

    /// `phys_footprint` from TASK_VM_INFO: the figure the system's memory limit is applied to.
    static func physFootprint() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : nil
    }

    /// Logs a long text in pieces: the unified log cuts long messages short.
    static func logLong(_ title: String, _ text: String) {
        let pieceLength = 800
        var start = text.startIndex
        var piece = 1
        let pieces = max(1, (text.count + pieceLength - 1) / pieceLength)
        while start < text.endIndex {
            let end = text.index(start, offsetBy: pieceLength, limitedBy: text.endIndex) ?? text.endIndex
            log.notice("\(title, privacy: .public) [\(piece)/\(pieces)] \(String(text[start..<end]), privacy: .public)")
            start = end
            piece += 1
        }
    }
}

/// Logs the MetricKit diagnostics the system delivers to the extension: crashes, hangs and, from
/// iOS 27, memory exceptions. Reports arrive on a later launch, never for the current one.
@MainActor
final class MetricsWatcher {
    private var task: Task<Void, Never>?
    private var legacy: LegacyDiagnosticsSubscriber?

    func start() {
        guard task == nil, legacy == nil else { return }
        if #available(iOS 27.0, *) {
            // Memory exceptions are reported only through the iOS 27 API.
            let manager = MetricManager()
            task = Task.detached(priority: .utility) {
                for await report in manager.diagnosticReports {
                    if case .memoryException = report.result {
                        Diagnostics.log.notice("MetricKit: memory exception")
                    }
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.sortedKeys]
                    let json = (try? encoder.encode(report)).map { String(decoding: $0, as: UTF8.self) } ?? "\(report)"
                    Diagnostics.logLong("MetricKit report", json)
                }
            }
        } else {
            let subscriber = LegacyDiagnosticsSubscriber()
            MXMetricManager.shared.add(subscriber)
            legacy = subscriber
        }
    }
}

/// MetricKit before iOS 27.
final class LegacyDiagnosticsSubscriber: NSObject, MXMetricManagerSubscriber {
    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads {
            Diagnostics.logLong("MetricKit payload", String(decoding: payload.jsonRepresentation(), as: UTF8.self))
        }
    }
}
