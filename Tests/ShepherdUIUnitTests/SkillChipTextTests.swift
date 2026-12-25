import AppKit
import Testing
@testable import ShepherdUI

/// The draft a composer field publishes (`SHSkillChips.text(of:)`) is a native string: Swift walks
/// and compares it on the fast UTF-8 path, not on the slow path of the text storage's bridged
/// UTF-16 copy that an appended-to-empty String would adopt.
@Suite("Skill chip text")
struct SkillChipTextTests {
    @Test(arguments: [
        "naïve 日本語 draft 🚀 " + String(repeating: "x", count: 200),
        String(repeating: "plain words ", count: 40),
    ])
    func aFieldsWordsComeOutAsANativeString(words: String) {
        let storage = NSTextStorage(string: words)
        let text = SHSkillChips.text(of: storage)
        #expect(text == storage.string)
        #expect(text.isContiguousUTF8)
    }

    @MainActor @Test(arguments: [
        "a /skill:debug b",
        "naïve 日本語 /skill:debug 🚀 " + String(repeating: "x", count: 200),
    ])
    func aChipDraftComesOutWhole(draft: String) throws {
        let token = try #require(draft.range(of: "/skill:debug"))
        let shown = try #require(SHSkillChips.attributed(draft, tokens: [token], name: { _ in "debug" },
                                                         attributes: [.font: NSFont.systemFont(ofSize: 13)]))
        let text = SHSkillChips.text(of: shown)
        #expect(text == draft)
        #expect(text.isContiguousUTF8)
    }
}

/// A chip is a whole word of the draft, for both composers: "◆" is a chip.
@Suite("Skill chip spacing")
@MainActor
struct SkillChipSpacingTests {
    private func field(_ shown: String) throws -> NSAttributedString {
        let draft = shown.replacingOccurrences(of: "◆", with: "/skill:debug")
        var tokens: [Range<String.Index>] = []
        var from = draft.startIndex
        while let token = draft.range(of: "/skill:debug", range: from..<draft.endIndex) {
            tokens.append(token)
            from = token.upperBound
        }
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13)]
        return SHSkillChips.attributed(draft, tokens: tokens, name: { _ in "debug" }, attributes: attributes)
            ?? NSAttributedString(string: draft, attributes: attributes)
    }

    struct Change: CustomTestStringConvertible, Sendable {
        var shown: String
        var range: NSRange
        var words: String
        var selection: NSRange
        var goesIn: String?
        var caret = 0
        var testDescription: String { "\(shown) \(range.location)+\(range.length) \"\(words)\"" }

        init(_ shown: String, _ location: Int, _ length: Int = 0, _ words: String, selection: NSRange? = nil,
             goesIn: String? = nil, caret: Int = 0) {
            (self.shown, self.words, self.goesIn, self.caret) = (shown, words, goesIn, caret)
            range = NSRange(location: location, length: length)
            self.selection = selection ?? NSRange(location: location, length: length)
        }
    }

    @Test(arguments: [
        Change("◆", 1, 0, "q", goesIn: " q", caret: 3),
        Change("◆ fix", 1, 0, "q", goesIn: " q", caret: 3),
        Change("◆", 0, 0, "q", goesIn: "q ", caret: 1),
        Change("◆", 1, 0, "pasted words", goesIn: " pasted words", caret: 14),
        Change("◆", 1, 0, "🚀", goesIn: " 🚀", caret: 4),
        Change("◆ ◆", 1, 1, "x", goesIn: " x ", caret: 3),
        // ⌫ on the space after a chip, then before one: the caret moves past it.
        Change("◆ fix", 1, 1, "", selection: NSRange(location: 2, length: 0), goesIn: " ", caret: 1),
        Change("fix ◆", 3, 1, "", selection: NSRange(location: 4, length: 0), goesIn: " ", caret: 3),
        // A forward delete lands after it.
        Change("fix ◆", 3, 1, "", selection: NSRange(location: 3, length: 0), goesIn: " ", caret: 4),
        // A selection deleted up against a chip.
        Change("◆ go fix", 1, 4, "", goesIn: " ", caret: 1),
        Change("◆ ◆", 1, 1, "", goesIn: " ", caret: 1),
    ])
    func aChangeAgainstAChipKeepsItsSpace(_ change: Change) throws {
        let spaced = SHSkillChips.spaced(change.words, replacing: change.range, in: try field(change.shown),
                                         selection: change.selection)
        #expect(spaced?.words == change.goesIn)
        #expect(spaced?.caret == change.caret)
    }

    @Test(arguments: [
        Change("◆ ", 2, 0, "q"),
        Change("◆", 1, 0, " "),
        // Nothing is left to join the name.
        Change("◆ ", 1, 1, ""),
        Change("◆", 1, 0, "\n"),
        Change("◆", 0, 0, "fix "),
        Change("◆", 0, 1, ""),
        Change("fix ◆", 0, 3, ""),
        Change("◆ fix", 2, 3, ""),
        Change("plain words", 5, 0, "q"),
        Change("◆", 1, 0, "\u{FFFC}"),
        Change("◆", 5, 0, "q"),
    ])
    func aChangeAwayFromAChipGoesInAsItIs(_ change: Change) throws {
        #expect(SHSkillChips.spaced(change.words, replacing: change.range, in: try field(change.shown),
                                    selection: change.selection) == nil)
    }

    @Test func anInputMethodOverASelectionAsksForBothSides() throws {
        let spaces = SHSkillChips.spaces(for: "x", replacing: NSRange(location: 1, length: 1), in: try field("◆ ◆"))
        #expect(spaces.lead == " " && spaces.trail == " ")
    }

    @Test(arguments: [
        ("fix ", 4, 0, "fix ◆", 5),
        ("fix", 3, 0, "fix ◆", 5),
        ("fix", 0, 0, "◆ fix", 1),
        ("◆", 1, 0, "◆ ◆", 3),
        ("◆ fix", 2, 3, "◆ ◆", 3),
    ])
    func aPastedChipKeepsItsSpaces(shown: String, location: Int, length: Int, result: String, caret: Int) throws {
        let into = try field(shown)
        let range = NSRange(location: location, length: length)
        let placed = SHSkillChips.placing(try field("◆"), replacing: range, in: into,
                                          attributes: [.font: NSFont.systemFont(ofSize: 13)])
        let after = NSMutableAttributedString(attributedString: into)
        after.replaceCharacters(in: range, with: placed.words)
        #expect(SHSkillChips.text(of: after) == result.replacingOccurrences(of: "◆", with: "/skill:debug"))
        #expect(placed.caret == caret)
    }
}
