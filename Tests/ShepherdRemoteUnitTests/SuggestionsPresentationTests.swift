import Foundation
import Testing
import ShepherdProtocol
@testable import ShepherdRemote

/// Settings ▸ Experiments ▸ Suggested instructions' words: where a line came from and when, since
/// when the experiment has been on, and how an added line reads.
@Suite("Suggestions presentation")
struct SuggestionsPresentationTests {
    static let now = Date(timeIntervalSince1970: 1_790_000_000) // 2026-09-21 14:13:20 UTC
    static let posix = Locale(identifier: "en_US_POSIX")
    static let utc = TimeZone(identifier: "UTC")!

    static func origin(_ kind: SuggestionSource.Kind, at time: Double) -> String {
        let suggestion = InstructionSuggestion(line: "- a", reason: "r", file: .agents, source: SuggestionSource(kind: kind, name: "n"),
                                               suggestedAt: time)
        return SuggestionsPresentation.origin(suggestion, now: now, locale: posix, timeZone: utc)
    }

    @Test func aSuggestionSaysWhereItCameFromAndWhen() {
        let automation = Self.origin(.automation, at: 1_790_000_000 - 7_200)
        #expect(automation.contains("automation") && automation.contains("2h ago"))
        let yesterday = Self.origin(.thread, at: 1_789_905_600) // Sep 20 12:00 UTC
        #expect(yesterday.contains("thread") && yesterday.contains("yesterday"))
        let older = Self.origin(.thread, at: 1_789_819_200)
        #expect(older.contains("thread") && older.contains("Sep 19"))
    }

    @Test func theExperimentSaysSinceWhenItHasBeenOn() {
        let on = SuggestedInstructionsSettings(enabled: true, since: 1_788_350_400) // Sep 2 12:00 UTC
        #expect(SuggestionsPresentation.sinceTag(on, locale: Self.posix, timeZone: Self.utc)?.contains("Sep 02") == true)
        #expect(SuggestionsPresentation.sinceTag(SuggestedInstructionsSettings(enabled: false, since: 1_788_350_400)) == nil)
    }

    @Test func anAddedLineReadsPlainWithWhereItCameFrom() {
        let added = AddedSuggestion(id: UUID(), line: "- Prefer table-driven tests in Go.", file: .agents, sourceName: "Ledger cleanup",
                                    addedAt: 1_789_732_800) // Sep 18 12:00 UTC
        #expect(SuggestionsPresentation.plainLine(added.line) == "Prefer table-driven tests in Go.")
        #expect(SuggestionsPresentation.plainLine("1. Run the linter.") == "Run the linter.")
        let note = SuggestionsPresentation.addedNote(added, locale: Self.posix, timeZone: Self.utc)
        #expect(note.contains("Sep 18") && note.contains("Ledger cleanup"))
    }

    @Test func buttonsAndLabelsNameWhatTheyDo() {
        #expect(SuggestionsPresentation.addTitle(.appendSystem) == "Add to APPEND_SYSTEM.md")
        #expect(SuggestionsPresentation.waitingTitle(3).hasPrefix("Waiting for you") && SuggestionsPresentation.waitingTitle(3).contains("3"))
        #expect(SuggestionsPresentation.waitingTitle(0) == "Waiting for you")
        #expect(SuggestionsPresentation.hostsWord == "every Mac", "Instructions are the fleet's: a line reaches every Mac")
    }
}
