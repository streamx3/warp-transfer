// SPDX-License-Identifier: MPL-2.0

import Foundation
import zlib

/// Per-chunk compression as the protocol defines it: every non-empty chunk is its own
/// complete zlib stream (RFC 1950: 2-byte header, DEFLATE body, Adler-32 trailer).
///
/// Apple's Compression framework calls raw DEFLATE "zlib" and cannot read or write this
/// format, so this goes straight to the system libz.
public enum Zlib {
    public enum Failure: Error, Equatable {
        case compressFailed(Int32)
        case corrupt(Int32)
        case truncated
        case outputTooLarge(limit: Int)
    }

    public static func compress(_ input: Data, level: Int32 = Z_DEFAULT_COMPRESSION) throws(Failure) -> Data {
        if input.isEmpty { return Data() }
        var bound = compressBound(uLong(input.count))
        var out = Data(count: Int(bound))
        let status = out.withUnsafeMutableBytes { dst in
            input.withUnsafeBytes { src in
                compress2(dst.baseAddress!.assumingMemoryBound(to: Bytef.self), &bound,
                          src.baseAddress!.assumingMemoryBound(to: Bytef.self), uLong(input.count), level)
            }
        }
        guard status == Z_OK else { throw .compressFailed(status) }
        out.count = Int(bound)
        return out
    }

    /// Inflates one complete stream, refusing to produce more than `limit` bytes.
    /// Bytes after the end of the stream are ignored, as the reference receiver does.
    public static func decompress(_ input: Data, limit: Int) throws(Failure) -> Data {
        if input.isEmpty { return Data() }
        var stream = z_stream()
        guard inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw .corrupt(Z_STREAM_ERROR)
        }
        defer { inflateEnd(&stream) }

        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var status: Int32 = Z_OK
        try input.withUnsafeBytes { (src: UnsafeRawBufferPointer) throws(Failure) in
            stream.next_in = UnsafeMutablePointer(mutating: src.bindMemory(to: Bytef.self).baseAddress!)
            stream.avail_in = uInt(src.count)
            repeat {
                let produced: Int = buffer.withUnsafeMutableBytes { dst in
                    stream.next_out = dst.bindMemory(to: Bytef.self).baseAddress!
                    stream.avail_out = uInt(dst.count)
                    status = inflate(&stream, Z_NO_FLUSH)
                    return dst.count - Int(stream.avail_out)
                }
                if status != Z_OK && status != Z_STREAM_END && status != Z_BUF_ERROR {
                    throw .corrupt(status)
                }
                if output.count + produced > limit { throw .outputTooLarge(limit: limit) }
                output.append(contentsOf: buffer[0..<produced])
                if status == Z_BUF_ERROR && stream.avail_in == 0 { throw .truncated }
            } while status != Z_STREAM_END
        }
        return output
    }
}
