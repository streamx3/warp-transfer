// SPDX-License-Identifier: MPL-2.0

import Foundation
import Testing
@testable import OutboxKit

@Suite struct SanitizedNameTests {
    @Test(arguments: [
        ("IMG_0001.HEIC", "IMG_0001.HEIC"),
        ("  report.pdf \n", "report.pdf"),
        ("", "Shared item"),
        ("   ", "Shared item"),
        (".", "Shared item"),
        ("..", "Shared item"),
        (" . ", "Shared item"),
        ("...", "..."),
        (".profile", ".profile"),
        ("/", "_"),
        (":", "_"),
        ("a/b:c.txt", "a_b_c.txt"),
        ("../../etc/passwd", ".._.._etc_passwd"),
        ("a\u{0}b\u{1F}c\u{7F}d\u{85}e\u{9F}f.txt", "abcdef.txt"),
        ("tab\there\nnew\rline", "tabherenewline"),
        ("line\u{2028}para\u{2029}.txt", "linepara.txt"),
        ("\u{202E}gpj.exe", "gpj.exe"),
        ("a\u{202A}b\u{202B}c\u{202C}d\u{202D}e.txt", "abcde.txt"),
        ("x\u{2066}y\u{2067}z\u{2068}w\u{2069}.txt", "xyzw.txt"),
        ("\u{200E}l\u{200F}r\u{061C}a.txt", "lra.txt"),
        ("\u{202E}", "Shared item"),
        ("\u{200F}.\u{200E}", "Shared item"),
    ])
    func cleaning(input: String, expected: String) {
        #expect(Naming.sanitized(input) == expected)
    }

    @Test func resultIsNFC() {
        let nfd = "Cafe\u{301}.txt"
        let name = Naming.sanitized(nfd)
        #expect(Array(name.unicodeScalars) == Array("Caf\u{E9}.txt".unicodeScalars))
        // A control between a letter and its combining mark is dropped, and the pair composes.
        #expect(Array(Naming.sanitized("e\u{7}\u{301}").unicodeScalars) == ["\u{E9}"])
    }

    @Test func fallback() {
        #expect(Naming.sanitized("", fallback: "Photo.heic") == "Photo.heic")
        #expect(Naming.sanitized("..", fallback: "a/b") == "a_b")
        #expect(Naming.sanitized("", fallback: "..") == "Shared item")
        #expect(Naming.sanitized("\u{0}", fallback: "") == "Shared item")
    }

    @Test func longASCIIKeepsItsExtension() {
        let name = Naming.sanitized(String(repeating: "a", count: 300) + ".txt")
        #expect(name.utf8.count == 255)
        #expect(name == String(repeating: "a", count: 251) + ".txt")
    }

    @Test func longTwoByteNameIsCutBetweenCharacters() {
        let name = Naming.sanitized(String(repeating: "\u{E9}", count: 200) + ".jpg")   // 404 bytes
        #expect(name.utf8.count == 254)                                                  // 125 × 2 + 4
        #expect(name == String(repeating: "\u{E9}", count: 125) + ".jpg")
    }

    @Test func longNFDNameIsComposedBeforeItIsCut() {
        let name = Naming.sanitized(String(repeating: "e\u{301}", count: 200) + ".jpg")  // 604 bytes as NFD
        #expect(name == String(repeating: "\u{E9}", count: 125) + ".jpg")
    }

    @Test func longThreeByteName() {
        let name = Naming.sanitized(String(repeating: "\u{6F22}", count: 100) + ".txt")  // 304 bytes
        #expect(name == String(repeating: "\u{6F22}", count: 83) + ".txt")
        #expect(name.utf8.count == 253)
    }

    @Test func longNameIsCutOnGraphemeBoundaries() {
        let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}"                       // 18 bytes, one grapheme
        let name = Naming.sanitized(String(repeating: family, count: 20) + ".png")
        #expect(name.utf8.count <= 255)
        #expect(name.hasSuffix(".png"))
        let stem = name.dropLast(4)
        #expect(stem.count == 13 && stem.allSatisfy { String($0) == family })
    }

    @Test func aHugeSingleGraphemeIsCutBetweenScalars() {
        // "q" has no precomposed form with an acute, so NFC leaves all 200 marks in one grapheme.
        let zalgo = "q" + String(repeating: "\u{301}", count: 200)                       // 401 bytes
        let name = Naming.sanitized(zalgo)
        #expect(name.utf8.count == 255)
        #expect(name.unicodeScalars.first == "q" && name.unicodeScalars.dropFirst().allSatisfy { $0 == "\u{301}" })
    }

    @Test func aLongTailIsNotTreatedAsAnExtension() {
        let name = Naming.sanitized(String(repeating: "a", count: 250) + "." + String(repeating: "b", count: 40))
        #expect(name == String(repeating: "a", count: 250) + ".bbbb")
        #expect(name.utf8.count == 255)
    }

    @Test func aCutStemDoesNotEndInSpace() {
        let name = Naming.sanitized(String(repeating: "a", count: 250) + "     tail.txt")
        #expect(name == String(repeating: "a", count: 250) + ".txt")
    }
}

@Suite struct UniqueNameTests {
    @Test func freeNameIsKept() {
        #expect(Naming.unique("a.txt", taken: []) == "a.txt")
        #expect(Naming.unique("a.txt", taken: ["b.txt", "a.txt.zip"]) == "a.txt")
    }

    @Test func duplicatesAreNumbered() {
        #expect(Naming.unique("IMG_0001.HEIC", taken: ["IMG_0001.HEIC"]) == "IMG_0001 (2).HEIC")
        #expect(Naming.unique("IMG_0001.HEIC", taken: ["IMG_0001.HEIC", "IMG_0001 (2).HEIC"]) == "IMG_0001 (3).HEIC")
        #expect(Naming.unique("README", taken: ["README"]) == "README (2)")
        #expect(Naming.unique(".hidden", taken: [".hidden"]) == ".hidden (2)")
        #expect(Naming.unique("archive.tar.gz", taken: ["archive.tar.gz"]) == "archive.tar (2).gz")
    }

    @Test func caseCollisions() {
        #expect(Naming.unique("PHOTO.JPG", taken: ["photo.jpg"]) == "PHOTO (2).JPG")
        #expect(Naming.unique("photo.jpg", taken: ["Photo.JPG", "PHOTO (2).jpg"]) == "photo (3).jpg")
        #expect(Naming.unique("STRASSE.txt", taken: ["stra\u{DF}e.txt"]) == "STRASSE (2).txt")
    }

    @Test func normalizationCollisions() {
        let nfc = "Caf\u{E9}.txt"
        let nfd = "Cafe\u{301}.txt"
        #expect(Naming.unique(nfc, taken: [nfd]) == "Caf\u{E9} (2).txt")
        #expect(Naming.unique(nfd, taken: [nfc]).hasSuffix(" (2).txt"))
        #expect(Naming.unique("CAF\u{C9}.TXT", taken: [nfd]) == "CAF\u{C9} (2).TXT")
    }

    @Test func aNumberedLongNameStillFits() {
        let long = Naming.sanitized(String(repeating: "a", count: 300) + ".txt")
        let next = Naming.unique(long, taken: [long])
        #expect(next.utf8.count <= 255)
        #expect(next.hasSuffix(" (2).txt"))
        let wide = Naming.sanitized(String(repeating: "\u{6F22}", count: 100) + ".txt")
        let wideNext = Naming.unique(wide, taken: [wide])
        #expect(wideNext.utf8.count <= 255 && wideNext.hasSuffix(" (2).txt"))
        #expect(wideNext.dropLast(8).allSatisfy { $0 == "\u{6F22}" })
    }
}

@Suite struct StoredNameTests {
    @Test(arguments: [
        // A bare title takes the source's extension.
        ("IMG_0001", "IMG_0001.HEIC", "IMG_0001.HEIC"),
        ("Report v1.2 final", "tmp-1A2B.pdf", "Report v1.2 final.pdf"),
        ("a/b", "x.jpg", "a_b.jpg"),
        // The suggestion's own extension wins.
        ("photo.jpeg", "IMG_0001.HEIC", "photo.jpeg"),
        // Nothing to add.
        ("Notes", "tmp-1A2B", "Notes"),
        ("album", "album", "album"),
        // No usable suggestion: the source's own name.
        ("..", "IMG_0001.HEIC", "IMG_0001.HEIC"),
        ("\u{202E}", "clip.mov", "clip.mov"),
    ])
    func storedName(suggested: String, source: String, expected: String) {
        #expect(Naming.storedName(suggested: suggested, sourceName: source) == expected)
    }

    @Test func noSuggestionUsesTheSourceName() {
        #expect(Naming.storedName(suggested: nil, sourceName: "IMG_0001.HEIC") == "IMG_0001.HEIC")
        #expect(Naming.storedName(suggested: nil, sourceName: "..") == "Shared item")
    }

    @Test func anAddedExtensionStillFits() {
        let name = Naming.storedName(suggested: String(repeating: "a", count: 300), sourceName: "x.HEIC")
        #expect(name == String(repeating: "a", count: 250) + ".HEIC")
    }
}

@Suite struct SharedTextTests {
    @Test func textOverSixtyFourKiBGoesAsAFile() {
        let limit = String(repeating: "a", count: 64 * 1024)
        #expect(!SharedText.sendsAsFile(limit, acceptsText: true))
        #expect(SharedText.sendsAsFile(limit + "a", acceptsText: true))
        // Counted in UTF-8 bytes, not characters.
        let wide = String(repeating: "\u{E9}", count: 32 * 1024)
        #expect(!SharedText.sendsAsFile(wide, acceptsText: true))
        #expect(SharedText.sendsAsFile(wide + "a", acceptsText: true))
    }

    @Test func aDeviceWithoutMessagesGetsAFile() {
        #expect(SharedText.sendsAsFile("hi", acceptsText: false))
        #expect(!SharedText.sendsAsFile("hi", acceptsText: true))
        #expect(SharedText.fileName == "Shared text.txt")
    }

    @Test func linkFormatting() throws {
        let url = try #require(URL(string: "https://example.com/a?b=c"))
        #expect(SharedText.linkMessage(title: "Example", url: url) == "Example\nhttps://example.com/a?b=c")
        #expect(SharedText.linkMessage(title: "  Example \n", url: url) == "Example\nhttps://example.com/a?b=c")
        #expect(SharedText.linkMessage(title: nil, url: url) == "https://example.com/a?b=c")
        #expect(SharedText.linkMessage(title: "", url: url) == "https://example.com/a?b=c")
        #expect(SharedText.linkMessage(title: " \n", url: url) == "https://example.com/a?b=c")
        #expect(SharedText.linkMessage(title: "https://example.com/a?b=c", url: url) == "https://example.com/a?b=c")
    }
}
