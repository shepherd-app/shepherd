import Testing
@testable import ShepherdProtocol

/// Settings asks one place what a harness doesn't run yet, and says so only while such a harness is on.
@Suite("Harness support")
struct HarnessSupportTests {
    private func rows(kestrel: Bool) -> [HostSettings.Harness] {
        [HostSettings.Harness(id: "pi", name: "Pi", note: "Built in", on: true),
         HostSettings.Harness(id: "kestrel", name: "Kestrel", note: "0.9.2", on: kestrel)]
    }

    @Test func kestrelRunsHooksAndSubagentProfiles() {
        #expect(HarnessSupport.missing(harness: "kestrel").isEmpty, "the host runs a Kestrel thread's hooks and helpers")
        #expect(!HarnessSupport.missing(.hooks, harness: "kestrel"))
        #expect(!HarnessSupport.missing(.subagentProfiles, harness: "kestrel"))
        #expect(HarnessSupport.missing(harness: "pi").isEmpty)
        #expect(HarnessSupport.missing(harness: "someday").isEmpty, "a harness this build doesn't know is never named")
    }

    @Test func claudeCodeSharesHostHooks() {
        let claude = HostSettings.Harness(id: "claude", name: "Claude Code", note: "", on: true)
        #expect(HarnessSupport.missing(harness: claude.id).isEmpty)
        #expect(HarnessSupport.note(.hooks, among: [claude]) == nil)
        #expect(HarnessSupport.pageFootnote(harness: claude)
            == "Claude Code uses Shepherd’s instructions, skills, tools and MCP servers.")
    }

    @Test func noNoteWhileEveryHarnessThatIsOnRunsTheFeature() {
        for feature in HarnessFeature.allCases {
            #expect(HarnessSupport.note(feature, among: rows(kestrel: true)) == nil)
            #expect(HarnessSupport.note(feature, among: rows(kestrel: false)) == nil)
            #expect(HarnessSupport.note(feature, among: []) == nil)
        }
    }

    @Test func aHarnessPageSaysWhatItSharesAndNothingMissing() {
        let kestrel = rows(kestrel: true)[1]
        #expect(HarnessSupport.gapSentence(harness: kestrel) == nil)
        #expect(HarnessSupport.pageFootnote(harness: kestrel)
            == "Kestrel uses Shepherd’s instructions, skills, tools and MCP servers.")
        #expect(HarnessSupport.pageFootnote(harness: rows(kestrel: true)[0]) == nil)
    }
}
