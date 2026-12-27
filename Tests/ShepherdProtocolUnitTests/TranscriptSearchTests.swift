import Foundation
import Testing
@testable import ShepherdProtocol

/// `TranscriptSearch.Needle` answers what `range(of:in:)` answers, whichever way it looks.
@Suite("Transcript search")
struct TranscriptSearchTests {
    private static func differences(_ queries: [String], _ texts: [String]) -> [String] {
        queries.flatMap { query in
            let needle = TranscriptSearch.Needle(query)
            return texts.filter { needle.isIn($0) != (TranscriptSearch.range(of: query, in: $0) != nil) }.map { "\(query.debugDescription) in \($0.debugDescription)" }
        }
    }

    @Test func plainTextIsSearchedIgnoringCase() {
        let texts = ["", "o", "Otters", "sea OTTER", "ott otte otter", "ot\nter", "@[`{", "It’s an otter — really ✅", "otte…r", "a\r\nb"]
        let queries = ["", "o", "otter", "OTTER", "Otter ", "otters", "@", "[", "`", "{", "\n", "\r", "a\r\nb", "’", "otter —", "zebra"]
        #expect(Self.differences(queries, texts) == [])
        #expect(TranscriptSearch.Needle("otter").isIn("sea OTTER") && !TranscriptSearch.Needle("otter").isIn("ott otte"))
    }

    /// Characters that equal ASCII letters in another case, join the letter before them, or vanish.
    @Test func textUnicodeCouldChangeAnswersAsBefore() {
        let odd = ["\u{212A}elvin", "ma\u{17F}t", "of\u{FB01}ce", "e\u{301}t", "\u{E9}t", "stra\u{DF}e", "\u{130}x", "na\u{EF}ve", "\u{FF21}bc", "a\u{200D}b", "a\u{AD}b",
                   "a\u{FE0F}b", "\u{1F0}a", "a\u{1F3FD}b", "\u{600}a", "a\u{2060}b", "k\u{338}", "漢字 kanji", "a\u{0}b"]
        let queries = ["k", "kelvin", "s", "mast", "fi", "office", "e", "et", "ss", "strasse", "i", "ix", "naive", "abc", "ab", "a", "b", "ja", "j", "kanji", "é"]
        #expect(Self.differences(queries, odd + odd.map { "Otter \($0) — \($0) x" }) == [])
    }

    /// Every character the byte search passes over, alone against all of ASCII and between two letters.
    @Test func charactersCalledPlainNeverMatchASCIIOrVanish() {
        let plain = TranscriptSearch.plainScalars.flatMap { $0 }.compactMap(Unicode.Scalar.init).map(String.init)
        let all = plain.joined(separator: "\n")
        for byte in UInt8(0x20)...0x7E {
            let query = String(UnicodeScalar(byte))
            #expect(TranscriptSearch.range(of: query, in: all) == nil, "\(query) matches a character called plain")
        }
        let between = plain.map { "a\($0)b" }.joined(separator: "\n")
        #expect(TranscriptSearch.range(of: "ab", in: between) == nil)
    }
}
