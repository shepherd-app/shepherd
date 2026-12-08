import Foundation
import Testing
import ShepherdCore

/// The host refuses a loop definition it can't run, in words the editor shows (spec §2).
@Suite("Loop definition validation")
struct LoopSpecValidationTests {
    static let metric = LoopMetricSpec(source: .command("scripts/bench.sh"), unit: "ms", target: 300)

    @Test func aWellFormedGoalLoopIsAccepted() {
        #expect(LoopSpec(goal: "p95 under 300 ms", metric: Self.metric).validationError == nil)
        #expect(LoopSpec(goal: "Ship it", continues: true).validationError == nil)
    }

    @Test(arguments: [
        (LoopSpec(goal: "  \n"), "A goal loop needs a goal."),
        (LoopSpec(goal: "g", onSlip: true), "The metric trigger needs a metric."),
        (LoopSpec(goal: "g", metric: LoopMetricSpec(source: .command("x"), target: 1, intervalSeconds: 180)),
         "Read the metric at most every 5 minutes."),
        (LoopSpec(goal: "g", budget: LoopBudget(cyclesPerDay: 25, openPRs: 2, tokensPerCycle: 4_000_000, stepSeconds: 7200), continues: true),
         "\"Continue\" needs a cycles-a-day cap of at most 24."),
        (LoopSpec(goal: "g", budget: LoopBudget(cyclesPerDay: 0, openPRs: 2, tokensPerCycle: 4_000_000, stepSeconds: 7200), continues: true),
         "\"Continue\" needs a cycles-a-day cap of at most 24."),
        (LoopSpec(goal: String(repeating: "x", count: LoopSpec.goalLimit + 1)), "Keep the goal under 2 KB."),
        (LoopSpec(goal: "g", doneCheck: .metric), "A metric done check needs a metric."),
        (LoopSpec(goal: "g", metric: LoopMetricSpec(source: .command("x"), target: .nan)), "The metric's target must be a number."),
        (LoopSpec(goal: "g", metric: LoopMetricSpec(source: .command(" "), target: 1)), "The metric needs a command."),
    ])
    func aDefinitionTheHostCantRunIsRefused(_ spec: LoopSpec, _ message: String) {
        #expect(spec.validationError == message)
    }

    @Test func fiveMinutesIsTheShortestReadingInterval() {
        #expect(LoopSpec(goal: "g", metric: LoopMetricSpec(source: .command("x"), target: 1, intervalSeconds: 300)).validationError == nil)
    }

    @Test func twentyFourCyclesADayIsTheMostAContinuingLoopRuns() {
        let budget = LoopBudget(cyclesPerDay: 24, openPRs: 2, tokensPerCycle: 4_000_000, stepSeconds: 7200)
        #expect(LoopSpec(goal: "g", budget: budget, continues: true).validationError == nil)
    }

    /// Rules that need the rest of the automation: a trigger, no existing-thread destination,
    /// and (v1) no Project.
    @Test func theAutomationAroundALoopIsCheckedToo() {
        var automation = Automation(name: "n", prompt: "p", cwd: "/r")
        automation.loop = LoopSpec(goal: "g")
        #expect(automation.loopValidationError == "A goal loop needs at least one trigger: a schedule, GitHub events, the metric or its signals.")
        automation.trigger = .schedule(AutomationSchedule(rrule: "FREQ=DAILY;BYHOUR=9;BYMINUTE=0"))
        #expect(automation.loopValidationError == nil)
        automation.destination = .thread(AgentID())
        #expect(automation.loopValidationError == "Only a run loop can send its runs to an existing thread.")
        automation.destination = .newThread
        automation.projectID = ProjectID()
        #expect(automation.loopValidationError == "Project loops are run loops for now: a goal loop can't belong to a Project.")
        var metricOnly = Automation(name: "n", prompt: "p", cwd: "/r")
        metricOnly.loop = LoopSpec(goal: "g", metric: Self.metric)
        #expect(metricOnly.loopValidationError == nil, "the metric trigger is a trigger")
        var signalOnly = Automation(name: "n", prompt: "p", cwd: "/r")
        signalOnly.loop = LoopSpec(goal: "g", onSignal: true)
        #expect(signalOnly.loopValidationError == nil, "the signal trigger is a trigger")
    }

    // MARK: MCP

    static let chat = LoopMCPSource(call: LoopMCPCall(server: "team-chat", tool: "search_messages", arguments: #"{"since":"{{since}}","oldest":{{sinceUnix}}}"#),
                                    items: "messages", id: "ts")
    static let count = LoopMetricSpec(source: .mcp(LoopMCPCall(server: "tracker", tool: "count_issues", arguments: #"{"state":"open"}"#), path: "total"),
                                      unit: "issues", target: 10)

    @Test func anMCPMetricAndSourceOnTheLoopsOwnServersAreAccepted() {
        let spec = LoopSpec(goal: "Bugs get fixed", metric: Self.count, signals: [.mcp(Self.chat)], mcpServers: ["team_chat", "tracker"],
                            onSignal: true, stepModels: LoopStepModels(suggest: LoopStepModel(model: "anthropic/claude-haiku-4-5", thinking: .low)),
                            writes: LoopWritePolicy(steps: [.build, .reflect], tools: ["team-chat/post_*"]))
        #expect(spec.validationError == nil, "pi treats - and _ in a server's name alike")
    }

    @Test(arguments: [
        (LoopSpec(goal: "g", metric: count, mcpServers: ["chat"]), "Add tracker to the loop's MCP servers to read it."),
        (LoopSpec(goal: "g", signals: [.mcp(chat)]), "Add team-chat to the loop's MCP servers to read it."),
        (LoopSpec(goal: "g", signals: [.mcp(LoopMCPSource(call: LoopMCPCall(server: "chat", tool: "search", arguments: "[1]")))], mcpServers: ["chat"]),
         "The search arguments must be a JSON object."),
        (LoopSpec(goal: "g", signals: [.mcp(LoopMCPSource(call: LoopMCPCall(server: "chat", tool: " ")))], mcpServers: ["chat"]),
         "Name the chat tool to call."),
        (LoopSpec(goal: "g", signals: [.mcp(LoopMCPSource(call: LoopMCPCall(server: "chat", tool: "search"), intervalSeconds: 30))], mcpServers: ["chat"]),
         "Poll chat at most once a minute."),
        (LoopSpec(goal: "g", signals: [.mcp(LoopMCPSource(call: LoopMCPCall(server: "chat", tool: "search"), id: ""))], mcpServers: ["chat"]),
         "Name the field that identifies each search item."),
        (LoopSpec(goal: "g", writes: LoopWritePolicy(tools: ["post_reply"])), "Name each write tool as server/tool (\"chat/post_reply\", \"tracker/update_*\")."),
        (LoopSpec(goal: "g", writes: LoopWritePolicy(steps: [.pick])), "Writes run in Suggest, Solutions, Build or Reflect."),
        (LoopSpec(goal: "g", stepModels: LoopStepModels(build: LoopStepModel(model: " "))), "Pick a model for each step that overrides the loop's."),
    ])
    func anMCPPieceTheHostCantRunIsRefused(_ spec: LoopSpec, _ message: String) {
        #expect(spec.validationError == message)
    }

    /// Settings carry a loop like any other field: nil keeps the saved one, and a definition the
    /// host can't run is refused with the rest unchanged.
    @Test func settingsApplyALoopOrKeepTheSavedOne() throws {
        var automation = Automation(name: "n", prompt: "p", cwd: "/r")
        try AutomationSettings(loop: LoopSpec(goal: "g", metric: Self.metric)).apply(to: &automation)
        #expect(automation.loop?.goal == "g")
        try AutomationSettings(limits: AutomationLimits(maxConcurrent: 1, maxPerDay: 5)).apply(to: &automation)
        #expect(automation.loop?.goal == "g", "nil keeps the saved loop")
        #expect(throws: AutomationSettingsError(message: "A goal loop needs a goal.")) {
            try AutomationSettings(loop: LoopSpec(goal: "")).apply(to: &automation)
        }
        #expect(automation.loop?.goal == "g")
        #expect(AutomationSettings(of: automation).loop == automation.loop)
    }
}
