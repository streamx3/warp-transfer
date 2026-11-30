// SPDX-License-Identifier: MPL-2.0

import Foundation
import MetricKit
import os

/// Logging for the device spikes (vault §18.10, S1 and S3): phases, memory, host lifecycle and
/// MetricKit reports. The extension's memory limit is unpublished, so its footprint is logged at
/// every phase. Read with Console or `log stream --predicate 'subsystem == "com.streamx3.warpcore.ios.share"'`.
enum Diagnostics {
    static let log = Logger(subsystem: "com.streamx3.warpcore.ios.share", category: "share")

    /// A phase change, with the process's footprint at that moment.
    static func phase(_ name: String) {
        log.notice("phase \(name, privacy: .public), footprint \(footprintText, privacy: .public)")
    }

    static func hostEvent(_ name: String) {
        log.notice("host \(name, privacy: .public), footprint \(footprintText, privacy: .public)")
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
