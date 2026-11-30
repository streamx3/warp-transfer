// SPDX-License-Identifier: MPL-2.0

import Foundation
import ImageIO

/// Small previews made by ImageIO from the staged copy.
///
/// Never a UIImage of the original: decoded size grows with pixel count, and a 48 MP photo would
/// cost about 190 MB, far past an extension's memory limit. A 160 px thumbnail costs about 100 KB.
enum Thumbnails {
    static let maxPixelSize = 160
    static let maxCount = 6

    /// A thumbnail of the image at `url`, rotated upright, or nil. Runs off the main actor; the
    /// caller makes one at a time.
    static func make(for url: URL) async -> CGImage? {
        await Task.detached(priority: .utility) { render(url) }.value
    }

    private static func render(_ url: URL) -> CGImage? {
        // Do not cache the full image when the source is opened.
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else { return nil }
        // IfAbsent, not Always: an embedded preview (HEIC, JPEG, RAW) is used when the file has
        // one, rather than decoding the full image.
        let options = [
            kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ] as CFDictionary
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options)
    }
}
