import Testing
import ShepherdRemote
@testable import ShepherdApp

@Suite("Subagent model field")
struct SubagentModelFieldTests {
    private let ids = ["custom/gemini-flash-2", "custom/claude-opus-1", "openai/gpt-5", "kestrel:openai/gpt-5"]

    @Test @MainActor func childDefaultsKeepTheHarnessThroughRelaunchAndClearToInherit() {
        let store = Fixture.defaults()
        let settings = AppSettings(store: store)
        for choice in ["openai/gpt-5", "kestrel:openai/gpt-5", ""] {
            settings.childModel = choice
            let reopened = AppSettings(store: store)
            #expect(reopened.childModel == choice)
            #expect(reopened.childEnvironment["SHEPHERD_CHILD_MODEL"] == choice)
        }
    }

    @Test func theSavedProfileDistinguishesHarnessesAndResetsByRemovingTheKey() {
        let source = "---\nname: scout\nthinking: high\n---\nInspect the changes.\n"
        var profile = SubagentProfileText(source)
        for id in ids {
            profile.set("model", scalar: id)
            let reopened = SubagentProfileText(profile.text)
            #expect(reopened.scalar("model") == id)
        }
        profile.set("model", scalar: nil)
        #expect(profile.text == source)
    }

    @Test func aQueryMatchesAnySubstringOfTheIdIgnoringCaseAndKeepsHarnessIdentity() {
        let picker = HarnessModelPicker(entries: ids.map { .init(id: $0) })
        for query in ["GEMINI-flash", "gemini flash"] {
            let options = picker.sections(tab: .harness(.pi), query: query, current: ids[0]).flatMap(\.rows)
            #expect(options.map(\.id) == [ids[0]])
            #expect(options.first?.isCurrent == true)
        }
        let matches = picker.sections(tab: .harness(.pi), query: "gpt", current: ids[3]).flatMap(\.rows)
        #expect(matches.map(\.id) == [ids[2], ids[3]])
        #expect(matches.filter(\.isCurrent).map(\.id) == [ids[3]])
    }
}
