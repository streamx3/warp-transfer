// SPDX-License-Identifier: MPL-2.0

import Foundation
import WarpWire

/// Turns an `OutgoingPlan` into the frame sequence of a StartTransfer stream.
///
/// Framing, as deployed peers expect it:
/// - directories and symlinks: exactly one frame, empty data, with stamp;
/// - files: frames of up to `blockSize` bytes, stamp on the first only; a file whose size is a
///   multiple of the block size (including zero) ends with one empty frame;
/// - no end-of-file marker: the next item's different path is the boundary.
struct PieceSource {
    let plan: OutgoingPlan
    let blockSize: Int
    let compress: Bool

    enum Failure: Error {
        case read(String, String)
    }

    /// Calls `emit` for every frame. `progress` receives uncompressed payload byte counts: each
    /// file frame's, just before `emit` gets that frame. Returns early, without error, when
    /// `isCancelled` reports true. Returns true once `emit` has had the last frame, false when it
    /// returned early: a caller must not take an early return for a complete stream
    /// (`TransferSnapshot.allWritten`).
    @discardableResult
    func run(isCancelled: @Sendable () -> Bool,
             progress: (Int) -> Void,
             emit: (WirePiece) async throws -> Void) async throws -> Bool {
        for item in plan.items {
            if isCancelled() { return false }
            var piece = WirePiece()
            piece.path = item.relativePath
            piece.kind = item.kind.rawValue
            piece.mode = item.mode
            var stamp = WireStamp()
            stamp.seconds = item.mtimeSeconds
            stamp.micros = item.mtimeMicros
            piece.stamp = stamp

            switch item.kind {
            case .directory:
                try await emit(piece)
            case .symlink:
                piece.linkTarget = item.linkTarget
                try await emit(piece)
            case .file:
                let handle: FileHandle
                do {
                    handle = try FileHandle(forReadingFrom: item.url)
                } catch {
                    throw Failure.read(item.relativePath, error.localizedDescription)
                }
                defer { try? handle.close() }
                var first = true
                while true {
                    if isCancelled() { return false }
                    let block: Data
                    do {
                        block = try handle.read(upToCount: blockSize) ?? Data()
                    } catch {
                        throw Failure.read(item.relativePath, error.localizedDescription)
                    }
                    var frame = WirePiece()
                    frame.path = item.relativePath
                    frame.kind = ItemKind.file.rawValue
                    frame.mode = item.mode
                    if first { frame.stamp = stamp; first = false }
                    frame.data = compress && !block.isEmpty ? try Zlib.compress(block) : block
                    progress(block.count)
                    try await emit(frame)
                    if block.count < blockSize { break }
                }
            }
        }
        return true
    }
}
