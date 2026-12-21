import Testing
@testable import ShepherdProtocol

/// Settings asks one place what a harness doesn't run yet, and says so only while such a harness is on.
@Suite("Harness support")
struct HarnessSupportTests {
    private func rows(kestrel: Bool) -> [HostSettings.Harness] {
        [HostSettings.Harness(id: "pi", name: "Pi", note: "Built in", on: true),
         HostSettings.Harness(id: "kestrel", name: "Kestrel", note: "0.9.2", on: kestrel)]
    }

    @Test func kestrelLacksSubagentProfilesToday() {
        #expect(HarnessSupport.missing(harness: "kestrel") == [.subagentProfiles])
        #expect(!HarnessSupport.missing(.hooks, harness: "kestrel"), "the host runs a Kestrel thread's hooks (`KestrelHooks`)")
        #expect(HarnessSupport.missing(harness: "pi").isEmpty)
        #expect(HarnessSupport.missing(harness: "someday").isEmpty, "a harness this build doesn't know is never named")
    }

    @Test func theNoteShowsOnlyWhileAHarnessThatLacksItIsOn() {
        #expect(HarnessSupport.note(.hooks, among: rows(kestrel: true)) == nil)
        #expect(HarnessSupport.note(.subagentProfiles, among: rows(kestrel: true)) == "Not on Kestrel yet")
        #expect(HarnessSupport.note(.subagentProfiles, among: rows(kestrel: false)) == nil)
        #expect(HarnessSupport.note(.subagentProfiles, among: []) == nil)
    }

    @Test func aHarnessPageSaysWhatItSharesAndLacks() {
        let kestrel = rows(kestrel: true)[1]
        #expect(HarnessSupport.pageFootnote(harness: kestrel)
            == "Kestrel uses Shepherd’s instructions, skills, tools and local MCP servers. Subagent profiles aren’t on Kestrel yet.")
        #expect(HarnessSupport.pageFootnote(harness: rows(kestrel: true)[0]) == nil)
    }
}
