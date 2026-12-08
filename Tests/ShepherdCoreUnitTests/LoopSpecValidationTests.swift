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
        #expect(automation.loopValidationError == "A goal loop needs at least one trigger: a schedule, GitHub events or the metric.")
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
