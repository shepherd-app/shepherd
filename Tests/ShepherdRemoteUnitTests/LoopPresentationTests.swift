import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdRemote

/// How a Goal loop's cycle, metric and list columns read (the LoopsList and LoopCycle boards).
@Suite("Loop presentation")
struct LoopPresentationTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let start = now.timeIntervalSince1970 - 3600
    static let latency = LoopSpec(goal: "p95 checkout latency under 300 ms",
                                  metric: LoopMetricSpec(source: .command("scripts/bench-checkout.sh --p95"), unit: "ms", target: 300))

    /// Cycle 7 as the board draws it: Suggest done in 4m, Solutions in 11m, Pick waiting.
    static var picking: LoopCycle {
        let suggest = LoopStepRecord(step: .suggest, agentID: AgentID(), state: .done, startedAt: start, endedAt: start + 240)
        let solve = LoopStepRecord(step: .solutions, agentID: AgentID(), suggestionID: "s1", state: .done,
                                   startedAt: start + 240, endedAt: start + 240 + 660)
        return LoopCycle(number: 7, revision: 4, trigger: "on schedule", startedAt: start, phase: .picking, steps: [suggest, solve],
                         options: [LoopOption(id: "b", suggestionID: "s1", letter: "B", title: "In-memory cache", recommended: true)])
    }

    @Test func resettingAStepModelKeepsItsOwnThinking() throws {
        var form = LoopSpecForm(Self.latency)
        form.setStepModel(.suggest, model: "kestrel:openai/gpt-5", thinking: .low)
        var reopened = LoopSpecForm(try form.spec())
        #expect(reopened.stepModel(.suggest)?.model == "kestrel:openai/gpt-5")
        reopened.setStepModel(.suggest, model: "", thinking: reopened.stepModel(.suggest)?.thinking)
        #expect(try reopened.spec()?.stepModels.suggest == LoopStepModel(thinking: .low))
    }

    @Test func aCycleWaitingOnAPickReadsAsTheBoardDoes() {
        let cells = LoopWords.steps(Self.picking, now: Self.now)
        #expect(cells.map(\.word) == ["Done, 4m", "Done, 11m", "Waits on you", "After your pick", "After the PR merges"])
        #expect(cells.map(\.actionTitle) == ["Open thread", "Open thread", "Pick an option", nil, nil])
        #expect(cells.filter { $0.state == .current }.map(\.step) == [.pick], "exactly one step is current")
        #expect(cells[2].attention)
    }

    @Test func aFailedStepOffersRetryAndAnEndedCycleHasNoCurrentStep() {
        var cycle = Self.picking
        cycle.phase = .interrupted
        cycle.steps[1].state = .interrupted
        let cells = LoopWords.steps(cycle, now: Self.now)
        #expect(cells[1].word == "Interrupted" && cells[1].action == .retry)
        #expect(!cells.contains { $0.state == .current })
        #expect(cells[3].word == "Not needed")
    }

    @Test func aStoppedStepOffersRetryWhileItsCycleCanUseOne() {
        var cycle = Self.picking
        cycle.steps[1].state = .stopped
        #expect(LoopWords.steps(cycle, now: Self.now)[1].action == .retry)
        var built = cycle
        built.phase = .building
        built.pick = LoopPick(optionID: "b", by: .auto, at: Self.start)
        #expect(LoopWords.steps(built, now: Self.now)[1].actionTitle == "Open thread", "past the pick")
        cycle.phase = .stopped
        #expect(LoopWords.steps(cycle, now: Self.now)[1].actionTitle == "Open thread", "the cycle is over")
    }

    @Test func metricsReadWithTheirUnit() {
        #expect(LoopWords.metric(412, unit: "ms") == "412 ms")
        #expect(LoopWords.metric(97, unit: "%") == "97%")
        #expect(LoopWords.metric(0.97, unit: "") == "0.97")
        #expect(LoopWords.metric(nil, unit: "ms") == "—")
        #expect(LoopWords.change(-56, unit: "ms") == "\u{2212}56 ms")
        #expect(LoopWords.metricLine(Self.latency.metric!) == "scripts/bench-checkout.sh --p95 · read hourly · lower is better")
        let readings = [LoopReading(at: Self.now.timeIntervalSince1970 - 30 * 86_400, value: 468),
                        LoopReading(at: Self.now.timeIntervalSince1970 - 86_400, failure: "timed out"),
                        LoopReading(at: Self.now.timeIntervalSince1970, value: 412)]
        #expect(LoopWords.trend(readings, metric: Self.latency.metric!, now: Self.now) == "\u{2212}56 ms in 30 days · 112 to go")
    }

    @Test func theLastColumnSaysWhatTheLoopWaitsOn() {
        let loop = Self.latency
        #expect(LoopWords.last(loop, cycle: Self.picking, goal: .working, now: Self.now).0 == "Pick waits on you, 45m")
        #expect(LoopWords.last(loop, cycle: Self.picking, goal: .working, now: Self.now).1 == .attention)
        var building = Self.picking
        building.phase = .building
        #expect(LoopWords.last(loop, cycle: building, goal: nil, now: Self.now).0 == "Building, cycle 7")
        var merged = Self.picking
        merged.phase = .done
        merged.endedAt = Self.now.timeIntervalSince1970 - 3 * 3600
        merged.pullRequestURL = "https://github.com/acme/shop/pull/311"
        merged.prState = .merged
        #expect(LoopWords.last(loop, cycle: merged, goal: .working, now: Self.now).0 == "PR #311 merged, 3h ago")
        #expect(LoopWords.last(loop, cycle: merged, goal: .met, now: Self.now).0 == "Goal met, watching")
        #expect(LoopWords.sidebarWord(Self.picking) == "pick" && LoopWords.sidebarWord(merged) == nil)
    }

    @Test func theGoalStateComesFromTheLatestReading() {
        let met = [LoopReading(at: 1, value: 288)]
        let slipped = [LoopReading(at: 1, value: 320)]
        let close = [LoopReading(at: 1, value: 310)]
        #expect(LoopWords.goalState(Self.latency, cycles: [], readings: met) == .met)
        #expect(LoopWords.goalState(Self.latency, cycles: [], readings: slipped) == .slipped)
        #expect(LoopWords.goalState(Self.latency, cycles: [], readings: close) == .working)
    }

    @Test func theFormRoundTripsASpecAndRefusesAnUnreadableTarget() throws {
        var spec = Self.latency
        spec.placement = .auto
        spec.pick = .recommended
        var form = LoopSpecForm(spec)
        #expect(try form.spec() == spec)
        form.target = "fast"
        #expect(form.error == "The target must be a number in ms.")
        form.kind = .run
        #expect(try form.spec() == nil, "a Run loop has no definition")
    }

    /// A loop with every setting away from its default: an MCP metric and source beside GitHub and
    /// command signals, scoped servers, starting on signals, step models, the write policy, notes.
    static var everything: LoopSpec {
        let call = LoopMCPCall(server: "tracker", tool: "count_issues", arguments: #"{"state":"open"}"#)
        let source = LoopMCPSource(call: LoopMCPCall(server: "team-chat", tool: "search_messages", arguments: #"{"after":"{{since}}"}"#),
                                   items: "messages", id: "ts", intervalSeconds: 120)
        return LoopSpec(goal: "No open bugs", metric: LoopMetricSpec(source: .mcp(call, path: "total"), unit: "bugs", better: .lower, target: 0,
                                                                   intervalSeconds: 900, slipPercent: 10),
                        signals: [.github(LoopGitHubSignals(issues: true, pullRequests: false, ciFailures: false, alerts: false, filter: "label:bug")),
                                  .command("npm audit --json"), .mcp(source)],
                        steps: LoopStepNotes(suggest: "Triage the newest first"), doneCheck: .command("swift test"), afterDone: .keepWatching,
                        pick: .recommended, explore: .all,
                        budget: LoopBudget(cyclesPerDay: 4, openPRs: 3, tokensPerCycle: 8_000_000, stepSeconds: 3600),
                        placement: .auto, mcpServers: ["tracker", "team-chat"], onSlip: true, continues: true, onSignal: true,
                        stepModels: LoopStepModels(suggest: LoopStepModel(model: "anthropic/claude-haiku-4-5", thinking: .low),
                                                   build: LoopStepModel(thinking: .high)),
                        writes: LoopWritePolicy(steps: [.build], tools: ["team-chat/post_*"]))
    }

    /// Every setting reads into the form and saves back as it was, and an edit of any one field
    /// saves that field alone: the rest of the loop comes through untouched.
    @Test func everySettingRoundTripsAndAnEditKeepsTheRest() throws {
        let spec = Self.everything
        #expect(try LoopSpecForm(spec).spec() == spec)
        typealias Edit = (name: String, form: (inout LoopSpecForm) throws -> Void, spec: (inout LoopSpec) -> Void)
        let tracker = { (tool: String, arguments: String, path: String?) in
            LoopMetricSpec.Source.mcp(LoopMCPCall(server: "tracker", tool: tool, arguments: arguments), path: path)
        }
        let edits: [Edit] = [
            ("goal", { $0.goal = "Fewer open bugs" }, { $0.goal = "Fewer open bugs" }),
            ("metric tool", { $0.mcpMetric.tool = "search_issues" },
             { $0.metric?.source = tracker("search_issues", #"{"state":"open"}"#, "total") }),
            ("metric arguments", { $0.mcpMetric.arguments = #"{"state":"all"}"# },
             { $0.metric?.source = tracker("count_issues", #"{"state":"all"}"#, "total") }),
            ("metric path", { $0.mcpMetric.path = "" }, { $0.metric?.source = tracker("count_issues", #"{"state":"open"}"#, nil) }),
            ("metric server", { $0.setMetricServer("bugs-db") }, {
                $0.metric?.source = .mcp(LoopMCPCall(server: "bugs-db", tool: "count_issues", arguments: #"{"state":"open"}"#), path: "total")
                $0.mcpServers.append("bugs-db")
            }),
            ("source", { form in
                var draft = LoopMCPSourceForm(try #require(form.mcpSources.first).source)
                draft.intervalSeconds = 600
                draft.items = ""
                try form.saveSource(draft, at: 2)
            }, { if case .mcp(var source) = $0.signals[2] { source.intervalSeconds = 600; source.items = nil; $0.signals[2] = .mcp(source) } }),
            ("new source", { form in
                var draft = LoopMCPSourceForm()
                draft.call.server = "ci"
                draft.call.tool = "failed_runs"
                try form.saveSource(draft, at: nil)
            }, {
                $0.signals.append(.mcp(LoopMCPSource(call: LoopMCPCall(server: "ci", tool: "failed_runs"))))
                $0.mcpServers.append("ci")
            }),
            ("remove signal", { $0.removeSignal(at: 1) }, { $0.signals.remove(at: 1) }),
            ("server", { $0.useServer("docs") }, { $0.mcpServers.append("docs") }),
            ("on signal", { $0.onSignal = false }, { $0.onSignal = false }),
            ("step model", { $0.setStepModel(.reflect, model: "openai/gpt-5", thinking: nil) },
             { $0.stepModels.reflect = LoopStepModel(model: "openai/gpt-5") }),
            ("step model cleared", { $0.setStepModel(.suggest, model: nil, thinking: nil) }, { $0.stepModels.suggest = nil }),
            ("write step", { $0.setWrites(true, in: .reflect) }, { $0.writes.steps = [.build, .reflect] }),
            ("write tool", { try $0.addWriteTool("tracker/close_issue") }, { $0.writes.tools.append("tracker/close_issue") }),
            ("pick", { $0.pick = .ask }, { $0.pick = .ask }),
            ("explore", { $0.explore = .top }, { $0.explore = .top }),
            ("budget", { $0.budget.openPRs = 1 }, { $0.budget.openPRs = 1 }),
            ("placement", { $0.placement = .thisMac }, { $0.placement = .thisMac }),
            ("continues", { $0.continues = false }, { $0.continues = false }),
            ("slip", { $0.onSlip = false }, { $0.onSlip = false }),
            ("done", { $0.doneCommand = "make test" }, { $0.doneCheck = .command("make test") }),
            ("target", { $0.target = "2" }, { $0.metric?.target = 2 }),
        ]
        for edit in edits {
            var form = LoopSpecForm(spec)
            try edit.form(&form)
            var expected = spec
            edit.spec(&expected)
            #expect(try form.spec() == expected, "editing the \(edit.name)")
        }
    }

    /// The editor offers an MCP tool's metric; its server joins the loop's servers, which steps then see.
    @Test func anMCPMetricIsOfferedAndNamesItsServer() throws {
        #expect(LoopSpecForm.MetricKind.allCases.contains(.mcp))
        var form = LoopSpecForm()
        form.kind = .goal
        form.goal = "No open bugs"
        form.setMetricKind(.mcp)
        form.target = "0"
        #expect(form.error == "Name the MCP server to call.")
        form.setMetricServer("tracker")
        form.mcpMetric.tool = "count_issues"
        form.mcpMetric.path = " total "
        let metric = try #require(try form.spec()?.metric)
        #expect(metric.source == .mcp(LoopMCPCall(server: "tracker", tool: "count_issues"), path: "total"))
        #expect(form.mcpServers == ["tracker"])
        #expect(form.metricRow == LoopEditorRow("Metric", detail: "tracker count_issues · total", value: "MCP tool"))
        form.mcpServers = []
        #expect(form.error == "Add tracker to the loop's MCP servers to read it.", "the host calls only servers the loop names")
        form.mcpMetric.arguments = "[1]"
        form.useServer("tracker")
        #expect(form.error == "The count_issues arguments must be a JSON object.")
    }

    /// A source polls once a minute at the most and names each item by a field; its page says so
    /// before it saves, and the loop refuses one that slipped through.
    @Test func aSourceRefusesAFastPollAndANamelessItem() throws {
        var draft = LoopMCPSourceForm()
        draft.call.server = "team-chat"
        draft.call.tool = "search_messages"
        #expect(draft.intervalSeconds == 300 && draft.id == "id" && draft.call.arguments == "{}")
        #expect(draft.error == nil)
        draft.intervalSeconds = 30
        #expect(draft.error == "Poll team-chat at most once a minute.")
        var form = LoopSpecForm(Self.everything)
        #expect(throws: LoopFormError("Poll team-chat at most once a minute.")) { try form.saveSource(draft, at: nil) }
        #expect(form.signals == Self.everything.signals, "a refused source changes nothing")
        draft.intervalSeconds = 60
        draft.id = " "
        #expect(draft.error == "Name the field that identifies each search_messages item.")
        draft.id = "ts"
        draft.call.arguments = #"{"after": "{{since}}"#
        #expect(draft.error == "The search_messages arguments must be a JSON object.")
        // One saved elsewhere at 30 seconds can't be saved again as it is.
        var spec = Self.everything
        spec.signals[2] = .mcp(LoopMCPSource(call: LoopMCPCall(server: "team-chat", tool: "search_messages"), intervalSeconds: 30))
        #expect(LoopSpecForm(spec).error == "Poll team-chat at most once a minute.")
    }

    /// Writes come after Pick: Build and Reflect can be given them, Suggest and Solutions can't (one
    /// written elsewhere can be taken away), and a write tool is named server/tool.
    @Test func writesStayAfterPick() throws {
        var form = LoopSpecForm(Self.everything)
        form.setWrites(true, in: .suggest)
        form.setWrites(true, in: .solutions)
        #expect(form.writes.steps == [.build])
        form.setWrites(true, in: .reflect)
        #expect(form.writes.steps == [.build, .reflect])
        #expect(!LoopSpecForm.canAllowWrites(.suggest) && !LoopSpecForm.canAllowWrites(.solutions))
        var spec = Self.everything
        spec.writes.steps = [.suggest, .build]
        form = LoopSpecForm(spec)
        #expect(form.writes(in: .suggest))
        form.setWrites(false, in: .suggest)
        #expect(try form.spec()?.writes.steps == [.build])
        #expect(throws: LoopFormError("Name each write tool as server/tool (\"chat/post_reply\", \"tracker/update_*\").")) {
            try form.addWriteTool("post_reply")
        }
        #expect(form.writes.tools == ["team-chat/post_*"])
        #expect(form.writesRow == LoopEditorRow("Writes", detail: "In Build · team-chat/post_*"))
        form.writes = LoopWritePolicy()
        #expect(form.writesRow.detail == "In Build and Reflect · any tool not marked read-only")
    }

    /// The summary rows read as LoopEditorPhone draws them.
    @Test func theSummaryRowsReadAsTheBoardDoes() {
        var form = LoopSpecForm()
        form.kind = .goal
        form.apply(LoopTemplate.builtIns.first { $0.id == "performance" }!)
        form.metricText = "scripts/bench-checkout.sh"
        form.target = "300"
        form.intervalSeconds = 3600
        #expect(form.metricRow == LoopEditorRow("Metric", detail: "scripts/bench-checkout.sh", value: "Command"))
        #expect(form.targetRow == LoopEditorRow("Target", detail: "Lower is better · read hourly", value: "300 ms"))
        #expect(form.doneRow == LoopEditorRow("Done when", detail: "Then keep watching", value: "Meets target"))
        let weekdays = AutomationTrigger.schedule(AutomationSchedule(rrule: "FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR;BYHOUR=9;BYMINUTE=0"))
        form.onSlip = true
        form.onSignal = false
        form.continues = false
        #expect(form.triggersRow(weekdays) == LoopEditorRow("Triggers", detail: "Weekdays at 09:00, and on a slip", value: "2"))
        #expect(form.pickRow == LoopEditorRow("Pick", detail: "Explore the top suggestion", value: "Ask me"))
        #expect(form.limitsRow(maxConcurrent: 2).detail == "2 at once · 6 a day · 2 open PRs")
        #expect(form.stepModelsRow == LoopEditorRow("Step models", detail: "Each step uses the loop's model"))
        form.setStepModel(.suggest, model: "anthropic/claude-haiku-4-5", thinking: .low)
        #expect(form.stepModelsRow == LoopEditorRow("Step models", detail: "Suggest: claude-haiku-4-5 · low", value: "1"))
        #expect(form.serversRow.detail == "Steps use no MCP servers")
    }

    /// A source on the loop's page: when it polled and polls next, what it has seen, why it fails.
    @Test func aSourcesStatusReadsInWords() {
        let now = Self.now.timeIntervalSince1970
        let fine = LoopSourceStatus(server: "team-chat", tool: "search_messages", lastPolledAt: now - 240, nextPollAt: now + 60, seen: 128)
        #expect(LoopWords.sourceStatus(fine, now: Self.now) == ("team-chat search_messages", "Polled 4m ago · next in 1m · 128 seen", false))
        let failing = LoopSourceStatus(server: "tracker", tool: "search_issues", nextPollAt: now + 300, failures: 2, problem: "tracker isn't signed in")
        #expect(LoopWords.sourceStatus(failing, now: Self.now)
                == ("tracker search_issues", "Not polled yet · next in 5m · 0 seen · 2 failed polls in a row · tracker isn't signed in", true))
    }

    @Test func aBuiltInFillsTheFormAndLeavesWhatItAsksFor() {
        var form = LoopSpecForm()
        form.kind = .goal
        form.apply(LoopTemplate.builtIns.first { $0.id == "performance" }!)
        #expect(form.kind == .goal && form.metricKind == .command && form.unit == "ms")
        #expect(form.target.isEmpty && form.metricText.isEmpty)
        #expect(form.error != nil, "the command and target are the person's to fill")
        form.metricText = "scripts/bench.sh"
        form.target = "300"
        #expect(form.error == nil)
    }
}
