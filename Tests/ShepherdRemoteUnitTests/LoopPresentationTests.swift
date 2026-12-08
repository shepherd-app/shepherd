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

    /// What the editor doesn't edit yet (an MCP metric and source, starting on signals, step models,
    /// the write policy) survives an edit of the rest, and reads in words.
    @Test func theFormKeepsAnMCPLoopsSettingsItDoesntEdit() throws {
        let call = LoopMCPCall(server: "tracker", tool: "count_issues", arguments: #"{"state":"open"}"#)
        let spec = LoopSpec(goal: "No open bugs", metric: LoopMetricSpec(source: .mcp(call, path: "total"), unit: "bugs", better: .lower, target: 0),
                            signals: [.mcp(LoopMCPSource(call: LoopMCPCall(server: "team-chat", tool: "search_messages"), items: "messages", id: "ts"))],
                            mcpServers: ["tracker", "team-chat"], onSignal: true,
                            stepModels: LoopStepModels(suggest: LoopStepModel(model: "anthropic/claude-haiku-4-5", thinking: .low)),
                            writes: LoopWritePolicy(tools: ["team-chat/post_*"]))
        var form = LoopSpecForm(spec)
        #expect(form.metricKind == .mcp && form.metricText == "tracker count_issues · total")
        #expect(!LoopSpecForm.MetricKind.allCases.contains(.mcp), "not offered until the editor can fill one in")
        #expect(form.signalWords.first == "MCP: team-chat search_messages")
        #expect(LoopWords.source(try #require(spec.metric).source) == "tracker count_issues")
        form.goal = "No open bugs, ever"
        var edited = spec
        edited.goal = "No open bugs, ever"
        #expect(try form.spec() == edited)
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
