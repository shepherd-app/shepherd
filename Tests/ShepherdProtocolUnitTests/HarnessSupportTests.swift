import Foundation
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
        #expect(HarnessSupport.hooksGap(among: [claude]) == nil)
        #expect(HarnessSupport.pageFootnote(harness: claude)
            == "Claude Code uses Shepherd’s instructions, skills, tools and MCP servers.")
        #expect(HookEvent.allCases.allSatisfy { HarnessSupport.runs($0, harness: claude.id) })
    }

    @Test func noNoteWhileEveryHarnessThatIsOnRunsTheFeature() {
        for feature in HarnessFeature.allCases {
            #expect(HarnessSupport.note(feature, among: rows(kestrel: true)) == nil)
            #expect(HarnessSupport.note(feature, among: rows(kestrel: false)) == nil)
            #expect(HarnessSupport.note(feature, among: []) == nil)
        }
    }

    @Test func codexSaysWhatItsToolHooksMiss() {
        let codex = HostSettings.Harness(id: "codex", name: "Codex", note: "", on: true)
        #expect(HarnessSupport.note(.hooks, among: [codex]) == "Partly on Codex")
        let said = HarnessSupport.gapSentence(harness: codex)
        #expect(said == HarnessSupport.hooksGap(among: [codex]))
        #expect(said?.contains("typed into a running command") == true)
        #expect(HookEvent.allCases.allSatisfy { HarnessSupport.runs($0, harness: "codex") })
    }

    @Test(arguments: [("muse", "Muse Code")])
    func museRunsEveryHook(_ id: String, _ name: String) {
        let harness = HostSettings.Harness(id: id, name: name, note: "", on: true)
        #expect(HarnessSupport.missing(harness: id).isEmpty)
        #expect(HarnessSupport.note(.hooks, among: [harness]) == nil)
        #expect(HarnessSupport.hooksGap(among: [harness]) == nil)
        #expect(HarnessSupport.gapSentence(harness: harness) == nil)
        #expect(HookEvent.allCases.allSatisfy { HarnessSupport.runs($0, harness: id) })
    }

    @Test func aRowFromAHostWithoutInstalledStillDecodes() throws {
        let old = Data(#"{"id":"codex","name":"Codex","note":"0.154.0","on":true}"#.utf8)
        #expect(try JSONDecoder().decode(HostSettings.Harness.self, from: old).installed == nil)
        let new = HostSettings.Harness(id: "codex", name: "Codex", note: "Not installed", on: false, installed: false)
        #expect(try JSONDecoder().decode(HostSettings.Harness.self, from: JSONEncoder().encode(new)) == new)
    }

    @Test func antigravityLacksToolAndCompactionHooks() {
        let muse = HostSettings.Harness(id: "muse", name: "Muse Code", note: "", on: true)
        let antigravity = HostSettings.Harness(id: "antigravity", name: "Antigravity", note: "1.6.2", on: true)
        #expect(HarnessSupport.missing(harness: "antigravity") == [.hooks])
        #expect(HarnessSupport.note(.hooks, among: [muse, antigravity]) == "Partly on Antigravity")
        #expect(HarnessSupport.note(.goals, among: [antigravity]) == nil)
        // Antigravity compacts on its own, and the page says so.
        let said = "On Antigravity, hooks before and after tools and on compaction don’t run, so they block nothing there."
        #expect(HarnessSupport.hooksGap(among: [muse, antigravity]) == said)
        #expect(HarnessSupport.gapSentence(harness: antigravity) == said)
        #expect(HarnessSupport.hooksGap(among: rows(kestrel: true)) == nil)
        for event in HookEvent.allCases {
            #expect(HarnessSupport.runs(event, harness: antigravity.id)
                == ![.preToolUse, .permissionRequest, .postToolUse, .preCompact, .postCompact].contains(event))
        }
    }

    @Test func anOffHarnessIsNeverNamed() {
        let off = HostSettings.Harness(id: "antigravity", name: "Antigravity", note: "", on: false)
        #expect(HarnessSupport.note(.hooks, among: [off]) == nil)
        #expect(HarnessSupport.hooksGap(among: [off]) == nil)
    }

    /// The host asks only these for one reply outside a thread; a harness it doesn't know is left out.
    @Test(arguments: HarnessJob.allCases)
    func onlyPiAndKestrelDoTheSmallJobs(_ job: HarnessJob) {
        #expect(["pi", "kestrel", "muse", "claude", "codex", "antigravity", "someday"].filter { HarnessSupport.does(job, harness: $0) }
                == ["pi", "kestrel"])
    }

    @Test(arguments: HarnessJob.allCases)
    func aSmallJobIsOfferedOnlyTheModelsThatCanDoIt(_ job: HarnessJob) {
        let pi = "openrouter/vendor/model:free", kestrel = "kestrel:openai/gpt", muse = "muse:meta/spark"
        let listing = ModelListing(models: [pi], defaultModel: pi, newThreadModels: [pi, kestrel, muse],
                                   enabledHarnesses: ["pi", "kestrel", "muse"], failedHarnesses: ["antigravity"], names: [muse: "Spark"])
        let offered = listing.offering(job)
        #expect(offered.forNewThreads.models == [pi, kestrel])
        #expect(offered.enabledHarnesses == ["pi", "kestrel"])
        #expect(offered.failedHarnesses == [], "nothing to try again on a harness that can't do the job")
        #expect(offered.name(of: muse) == "Spark", "a saved model of another harness keeps its name")
        // A host from before harnesses lists pi's models alone.
        let older = ModelListing(models: [pi], defaultModel: pi)
        #expect(older.offering(job) == older)
    }

    @Test func aHarnessPageSaysWhatItSharesAndNothingMissing() {
        let kestrel = rows(kestrel: true)[1]
        #expect(HarnessSupport.gapSentence(harness: kestrel) == nil)
        #expect(HarnessSupport.pageFootnote(harness: kestrel)
            == "Kestrel uses Shepherd’s instructions, skills, tools and MCP servers.")
        #expect(HarnessSupport.pageFootnote(harness: rows(kestrel: true)[0]) == nil)
    }
}
