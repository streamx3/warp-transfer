// SPDX-License-Identifier: MPL-2.0

import Foundation

/// Base64 as the protocol carries the sealed certificate: standard alphabet with padding,
/// wrapped at 76 characters with LF, and a trailing LF after the last line (none for empty
/// input). Decoding tolerates any line breaks or none.
public enum MIMEBase64 {
    public static func encode(_ data: some DataProtocol) -> String {
        let d = Data(data)
        if d.isEmpty { return "" }
        // Foundation wraps but never terminates the final line.
        return d.base64EncodedString(options: [.lineLength76Characters, .endLineWithLineFeed]) + "\n"
    }

    public static func decode(_ text: String) -> Data? {
        // Only strip whitespace; anything else that is not base64 must fail, rather than be
        // skipped silently as .ignoreUnknownCharacters would.
        let compact = text.unicodeScalars.filter { !" \t\r\n".unicodeScalars.contains($0) }
        return Data(base64Encoded: String(String.UnicodeScalarView(compact)))
    }
}
