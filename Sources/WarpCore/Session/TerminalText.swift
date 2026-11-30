// SPDX-License-Identifier: MPL-2.0

/// Makes text that came from the network safe to print on a terminal.
///
/// Device names, host names, file names, messages and error texts are chosen by peers. Printed
/// raw, an ESC starts a control sequence (colours, cursor moves, window titles, and on some
/// terminals far worse), CR and BS overwrite what the line already says, a newline forges a
/// line of its own, and bidi overrides reorder what is shown. Every C0 and C1 control, DEL, the
/// Unicode line and paragraph separators and the bidi controls are therefore shown as a visible
/// `\u{XX}` instead; everything else, joiners in emoji and scripts included, is kept.
public enum TerminalText {
    public static func sanitized(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: isUnsafe) else { return text }
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if isUnsafe(scalar) {
                out.append(contentsOf: "\\u{\(String(scalar.value, radix: 16, uppercase: true))}".unicodeScalars)
            } else {
                out.append(scalar)
            }
        }
        return String(out)
    }

    static func isUnsafe(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x00...0x1F, 0x7F...0x9F: true                         // C0 (ESC, CR, BS, LF...), DEL, C1 (CSI...)
        case 0x2028, 0x2029: true                                   // line and paragraph separators
        case 0x061C, 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069: true   // bidi marks, embeddings, overrides, isolates
        default: false
        }
    }
}
