// SPDX-License-Identifier: MPL-2.0

import Foundation

/// Names for shared items. A provider's suggested name becomes a top-level name in the offer, so
/// it must be a single, legal, unambiguous file name on the phone and on every receiver.
public enum Naming {
    public static let defaultFallback = "Shared item"
    /// APFS, HFS+ and ext4 all stop at 255 bytes of UTF-8 per name.
    public static let maxNameBytes = 255
    /// Anything longer after the last dot is not treated as an extension, so it is not kept whole
    /// when a long name is cut.
    static let maxExtensionBytes = 32

    /// A usable file name made from `suggested`:
    /// - NFC, the form the phone's providers mostly use;
    /// - without C0/C1 controls, DEL, line and paragraph separators, or bidi controls (which can
    ///   make "gpj.exe" read as "exe.jpg");
    /// - "/" and ":" replaced with "_" (":" is "/" in Finder);
    /// - trimmed, and never empty, "." or "..": those become `fallback`;
    /// - at most 255 UTF-8 bytes, cut on a grapheme boundary with the extension kept.
    public static func sanitized(_ suggested: String, fallback: String = defaultFallback) -> String {
        let cleaned = clean(suggested)
        if isUsable(cleaned) { return fitted(cleaned) }
        let other = clean(fallback)
        return isUsable(other) ? fitted(other) : defaultFallback
    }

    /// The name a shared item is stored under: `suggested` made safe, or the source's own name
    /// if there is no usable suggestion. A suggestion without an extension takes the source's
    /// ("IMG_0001" for IMG_0001.HEIC): providers may suggest a bare title, and a receiver needs
    /// the extension to open the file.
    public static func storedName(suggested: String?, sourceName: String) -> String {
        let name = sanitized(suggested ?? sourceName, fallback: sourceName)
        let sourceExtension = split(sanitized(sourceName)).ext
        guard split(name).ext.isEmpty, !sourceExtension.isEmpty else { return name }
        return sanitized(name + sourceExtension)
    }

    /// `name`, or "IMG_0001 (2).HEIC", "(3)", ... if it is taken.
    ///
    /// Names are compared ignoring case and Unicode normalization, the loosest rule any receiver
    /// applies: a Mac volume is case-insensitive by default, and APFS and HFS+ treat the NFC and
    /// NFD spellings of "Café" as one name. Two items that differ only that way would collide
    /// when the receiver saves them.
    public static func unique(_ name: String, taken: Set<String>) -> String {
        let keys = Set(taken.map(comparisonKey))
        if !keys.contains(comparisonKey(name)) { return name }
        let (stem, ext) = split(name)
        var n = 2
        while true {
            let suffix = " (\(n))"
            let room = maxNameBytes - suffix.utf8.count - ext.utf8.count
            let candidate = cut(stem, toBytes: room) + suffix + ext
            if !keys.contains(comparisonKey(candidate)) { return candidate }
            n += 1
        }
    }

    // MARK: Details

    static func comparisonKey(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping
            .folding(options: [.caseInsensitive], locale: nil)
            .precomposedStringWithCanonicalMapping
    }

    private static func clean(_ name: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in name.unicodeScalars where !isRemoved(scalar) {
            scalars.append(scalar == "/" || scalar == ":" ? "_" : scalar)
        }
        // Normalize after removing: dropping a control between a letter and a combining mark
        // leaves a pair that NFC composes.
        return String(scalars).precomposedStringWithCanonicalMapping
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isRemoved(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x00...0x1F, 0x7F, 0x80...0x9F: true             // C0, DEL, C1
        case 0x2028, 0x2029: true                              // line and paragraph separators
        case 0x202A...0x202E, 0x2066...0x2069: true            // bidi embeddings, overrides, isolates
        case 0x200E, 0x200F, 0x061C: true                      // LRM, RLM, ALM
        default: false
        }
    }

    private static func isUsable(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".."
    }

    /// `name` cut to `maxNameBytes`, keeping its extension.
    private static func fitted(_ name: String) -> String {
        if name.utf8.count <= maxNameBytes { return name }
        let (stem, ext) = split(name)
        return cut(stem, toBytes: maxNameBytes - ext.utf8.count) + ext
    }

    /// The stem and the extension with its dot. A leading dot does not start an extension, and
    /// neither does a long or spaced tail ("Report v1.2 final").
    static func split(_ name: String) -> (stem: String, ext: String) {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return (name, "") }
        let ext = name[dot...]
        guard ext.count > 1, ext.utf8.count <= maxExtensionBytes, !ext.contains(where: \.isWhitespace)
        else { return (name, "") }
        return (String(name[..<dot]), String(ext))
    }

    /// The longest prefix of `text` within `limit` UTF-8 bytes, ending on a grapheme boundary.
    /// Never empty for a non-empty `text`: a single grapheme over the limit (a long run of
    /// combining marks) is cut between scalars instead.
    private static func cut(_ text: String, toBytes limit: Int) -> String {
        if text.utf8.count <= limit { return text }
        var end = text.startIndex
        var used = 0
        for index in text.indices {
            let size = text[index].utf8.count
            if used + size > limit { break }
            used += size
            end = text.index(after: index)
        }
        if end == text.startIndex {
            var scalars = String.UnicodeScalarView()
            for scalar in text.unicodeScalars {
                let size = UTF8.width(scalar)
                if used + size > limit { break }
                used += size
                scalars.append(scalar)
            }
            return String(scalars)
        }
        // A cut stem should not end in a space before the extension or the " (2)".
        var stem = text[..<end]
        while stem.count > 1, let last = stem.last, last.isWhitespace { stem = stem.dropLast() }
        return String(stem)
    }
}

/// How shared text and links travel.
public enum SharedText {
    /// The name of the file a text goes in when it cannot be sent as a message.
    public static let fileName = "Shared text.txt"
    /// The most UTF-8 a message may carry. Upstream shows a message in a desktop notification and
    /// a dialog; anything longer is more useful as a file.
    public static let maxMessageBytes = 64 * 1024

    /// Whether `text` goes out as `fileName` (which needs an Accept) rather than a message: it is
    /// over 64 KiB of UTF-8, or the device does not take messages.
    public static func sendsAsFile(_ text: String, acceptsText: Bool) -> Bool {
        !acceptsText || text.utf8.count > maxMessageBytes
    }

    /// "title\nURL", or the URL alone when the title is empty or is the URL itself.
    public static func linkMessage(title: String?, url: URL) -> String {
        let link = url.absoluteString
        let title = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return title.isEmpty || title == link ? link : "\(title)\n\(link)"
    }
}
