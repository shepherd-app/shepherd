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
        // Claude Code compacts on its own, and the page says so.
        let gap = "On Claude Code, compaction hooks don’t run."
        #expect(HarnessSupport.hooksGap(among: [claude]) == gap)
        #expect(HarnessSupport.pageFootnote(harness: claude)
            == "Claude Code uses Shepherd’s instructions, skills, tools and MCP servers. " + gap)
        for event in HookEvent.allCases {
            #expect(HarnessSupport.runs(event, harness: claude.id) == ![.preCompact, .postCompact].contains(event))
        }
    }

    @Test func noNoteWhileEveryHarnessThatIsOnRunsTheFeature() {
        for feature in HarnessFeature.allCases {
            #expect(HarnessSupport.note(feature, among: rows(kestrel: true)) == nil)
            #expect(HarnessSupport.note(feature, among: rows(kestrel: false)) == nil)
            #expect(HarnessSupport.note(feature, among: []) == nil)
        }
    }

    @Test func museSaysWhichHooksDoNotRun() {
        let muse = HostSettings.Harness(id: "muse", name: "Muse Code", note: "1.5.1", on: true)
        #expect(HarnessSupport.missing(.hooks, harness: "muse"))
        #expect(!HarnessSupport.missing(.subagentProfiles, harness: "muse"))
        #expect(HarnessSupport.note(.hooks, among: [muse]) == "Partly on Muse Code")
        let said = "On Muse Code, only thread start, thread end, compaction and notification hooks run. "
            + "Hooks on messages, tools, stopping and subagents don’t run, so they block nothing there."
        #expect(HarnessSupport.hooksGap(among: [muse]) == said)
        #expect(HarnessSupport.gapSentence(harness: muse) == said + " Goals aren’t on Muse Code yet.")
        #expect(HarnessSupport.missing(.goals, harness: "muse"))
        #expect(!HarnessSupport.missing(.goals, harness: "kestrel"))
        #expect(HarnessSupport.hooksGap(among: rows(kestrel: true)) == nil)
        for event in [HookEvent.userPromptSubmit, .preToolUse, .postToolUse, .stop, .subagentStart, .subagentStop] {
            #expect(!HarnessSupport.runs(event, harness: "muse"))
            #expect(HarnessSupport.runs(event, harness: "kestrel"))
        }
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
                                   enabledHarnesses: ["pi", "kestrel", "muse"], names: [muse: "Spark"])
        let offered = listing.offering(job)
        #expect(offered.forNewThreads.models == [pi, kestrel])
        #expect(offered.enabledHarnesses == ["pi", "kestrel"])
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
