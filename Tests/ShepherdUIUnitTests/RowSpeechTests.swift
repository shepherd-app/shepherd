import Testing
@testable import ShepherdUI

/// What VoiceOver hears as a field's arrow keys move a list's highlight. The poster is injected: a posted announcement can't
/// be observed.
@Suite("Row speech")
@MainActor
struct RowSpeechTests {
    @MainActor final class Heard {
        var words: [String] = []
        var built = 0

        func speech(on: Bool = true) -> SHRowSpeech {
            SHRowSpeech(isOn: { on }, post: { [self] in words.append($0) })
        }
    }

    @Test func aKeySaysTheRowItLandsOnAndSaysItAgainAtTheEnd() {
        let heard = Heard()
        let rows = ["First", "Last"]
        for index in [1, 1] {
            heard.speech().say { rows[index] }
        }
        #expect(heard.words == ["Last", "Last"])
        heard.speech().say { nil }
        #expect(heard.words.count == 2, "no row, nothing said")
    }

    @Test func nothingIsBuiltWithVoiceOverOff() {
        let heard = Heard()
        heard.speech(on: false).say {
            heard.built += 1
            return "First"
        }
        #expect(heard.built == 0 && heard.words.isEmpty)
    }

    @Test func thePaletteAndJumpRowsAreLabelledWithTheirWords() {
        #expect(SHRowSpeech.palette(title: "New thread", context: nil) == "New thread")
        #expect(SHRowSpeech.palette(title: "Fix login", context: "shop") == "Fix login, shop")
        #expect(SHRowSpeech.jump(title: "Cart", meta: "Checkout · 2m", tag: "this board") == "Cart, Checkout · 2m, this board")
        #expect(SHRowSpeech.jump(title: "Cart", meta: "Checkout", tag: nil) == "Cart, Checkout")
    }

    @Test func aSlashAMentionAndAModelRowAreLabelledWithTheirWords() {
        #expect(SHSlashCommand(name: "compact", description: "Summarize the thread").spokenLabel == "/compact, Summarize the thread")
        #expect(SHSlashCommand(name: "anthropic", description: "Claude Max", lead: "/login",
                               status: .init("Signed in", tone: .done)).spokenLabel == "/login anthropic, Claude Max, Signed in")
        #expect(SHMentionRow(id: "b", kind: .board, title: "Cart", crumbs: ["Checkout"], subtitle: "4 elements",
                             trailing: .drill).spokenLabel == "Checkout, Cart, 4 elements")
        #expect(SHMentionRow(id: "t", kind: .thread, title: "Fix login", subtitle: "shop", trailing: .pick,
                             state: .running).spokenLabel == "Fix login, \(AgentState.running.label.lowercased()), shop")
        #expect(SHHarnessModelRow(id: "m", title: "opus", fast: true, isCurrent: true, name: "anthropic/opus")
            .spokenLabel(source: "Anthropic") == "anthropic/opus, Anthropic, current, offers Fast")
        #expect(SHHarnessModelRow(id: "m", title: "opus", name: "anthropic/opus").spokenLabel(source: nil) == "anthropic/opus")
        #expect(SHHarnessModelRow(id: "m", title: "Opus 5", name: "anthropic/opus", spoken: "Claude Opus 5").spokenLabel(source: nil) == "Claude Opus 5")
    }

    @Test func anEmptyListHasItsOwnWords() {
        #expect(SHMentionEmpty.nothingMatches(query: "pricng", searched: "Designs").words == "Nothing matches “pricng”")
        #expect(SHSlashMenu.emptyText(query: "zz") == "No command matches “/zz”")
    }
}
