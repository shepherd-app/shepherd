import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions

/// A Goal loop's cycle as a state machine (`LoopCycles`): which step starts next, when a person is
/// needed, what a guardrail does, and what survives a restart. No threads: events in, effects out.
@Suite("Loop cycles")
struct LoopCyclesTests {
    static let suggester = AgentID(rawValue: "suggest-thread")
    static let solver = AgentID(rawValue: "solutions-thread")
    static let builder = AgentID(rawValue: "build-thread")
    static let reflector = AgentID(rawValue: "reflect-thread")
    static let pr = "https://github.com/acme/checkout/pull/318"

    static func spec(pick: LoopPickMode = .ask, explore: LoopExplore = .top, tokens: Int = 4_000_000) -> LoopSpec {
        LoopSpec(goal: "p95 of checkout under 300 ms", pick: pick, explore: explore,
                 budget: LoopBudget(cyclesPerDay: 6, openPRs: 2, tokensPerCycle: tokens, stepSeconds: 7200))
    }

    static func context(_ spec: LoopSpec = spec(), now: Double = 1_000, openPRs: Int = 0) -> LoopCycles.Context {
        LoopCycles.Context(name: "Checkout latency", spec: spec, now: now, openPRs: openPRs)
    }

    /// A build that takes over reads what the one before it held, which may not know of held settles.
    @Test func aRuntimeFromABuildThatHeldNoSettlesIsRead() throws {
        var runtime = LoopRuntime()
        runtime.buildSettled[Self.builder] = 1_000
        runtime.heldSettles = [Self.suggester]
        let data = try JSONEncoder().encode(runtime)
        #expect(try JSONDecoder().decode(LoopRuntime.self, from: data).heldSettles == [Self.suggester])
        var older = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        older["heldSettles"] = nil
        let read = try JSONDecoder().decode(LoopRuntime.self, from: JSONSerialization.data(withJSONObject: older))
        #expect(read.heldSettles.isEmpty && read.buildSettled == [Self.builder: 1_000])
    }

    static let suggestions = [
        LoopSuggestion(id: "x", title: "Cache tax rates per region", evidence: ["trace 42"], impact: "p95 −80 ms", confidence: .high),
        LoopSuggestion(id: "y", title: "Batch inventory lookups", impact: "p95 −30 ms"),
    ]
    static let options = [
        LoopOption(id: "1", suggestionID: "", letter: "", title: "Redis cache", summary: "Shared cache"),
        LoopOption(id: "2", suggestionID: "", letter: "", title: "In-memory LRU, 10 min TTL", summary: "Per process", recommended: true),
        LoopOption(id: "3", suggestionID: "", letter: "", title: "Precompute nightly", summary: "Batch job"),
    ]

    /// Applies events in order, collecting every effect.
    static func run(_ cycle: LoopCycle, _ events: [LoopCycles.Event], _ context: LoopCycles.Context = context()) throws -> (LoopCycle, [LoopCycles.Effect]) {
        var cycle = cycle
        var effects: [LoopCycles.Effect] = []
        for event in events {
            let (next, more) = try LoopCycles.next(cycle, event, context)
            cycle = next
            effects += more
        }
        return (cycle, effects)
    }

    /// A cycle waiting for its pick: suggested, top suggestion solved.
    static func picking(_ spec: LoopSpec = spec()) throws -> LoopCycle {
        let (start, _) = LoopCycles.start(number: 7, trigger: "Run now", now: 900)
        return try run(start, [.stepStarted(.suggest, agentID: suggester, suggestionID: nil), .suggested(suggestions, by: suggester),
                               .stepStarted(.solutions, agentID: solver, suggestionID: "s1"), .solved(options, by: solver)],
                       context(spec)).0
    }

    @Test func suggestStartsSolutionsForTheTopSuggestionOnly() throws {
        let (start, opening) = LoopCycles.start(number: 7, trigger: "Run now", now: 900)
        #expect(opening.contains(.startStep(.suggest, suggestionID: nil)))
        let (cycle, effects) = try Self.run(start, [.stepStarted(.suggest, agentID: Self.suggester, suggestionID: nil),
                                                    .suggested(Self.suggestions, by: Self.suggester)])
        #expect(cycle.phase == .solving)
        #expect(cycle.suggestions.map(\.state) == [.exploring, .open])
        #expect(effects.filter { if case .startStep = $0 { true } else { false } } == [.startStep(.solutions, suggestionID: "s1")])
        #expect(cycle.steps.first?.state == .done)
        #expect(cycle.revision > start.revision)
    }

    @Test func pickAskWaitsForAPersonAndRecommendedBuildsAtOnce() throws {
        let asking = try Self.picking()
        #expect(asking.phase == .picking && asking.pick == nil)
        #expect(asking.options.map(\.letter) == ["A", "B", "C"] && asking.options.filter(\.recommended).map(\.letter) == ["B"])

        let (start, _) = LoopCycles.start(number: 7, trigger: nil, now: 900)
        let auto = Self.spec(pick: .recommended)
        let (built, effects) = try Self.run(start, [.stepStarted(.suggest, agentID: Self.suggester, suggestionID: nil),
                                                    .suggested(Self.suggestions, by: Self.suggester),
                                                    .stepStarted(.solutions, agentID: Self.solver, suggestionID: "s1"),
                                                    .solved(Self.options, by: Self.solver)], Self.context(auto))
        #expect(built.phase == .building && built.pick?.by == .auto && built.pick?.optionID == "s1-b")
        #expect(effects.contains(.startStep(.build, suggestionID: "s1")))
        #expect(!effects.contains { if case .notify(.pick, _, _) = $0 { true } else { false } }, "nobody is asked")
    }

    @Test func aPickOnAnOutdatedRevisionIsRefused() throws {
        let cycle = try Self.picking()
        let error = #expect(throws: LoopCycles.Refusal.self) {
            try LoopCycles.control(cycle, revision: cycle.revision - 1, .pick(optionID: "s1-a", text: nil, by: .person), Self.context())
        }
        #expect(error?.code == RemoteAutomationRequest.staleRevisionCode)
        let (picked, effects) = try LoopCycles.control(cycle, revision: cycle.revision, .pick(optionID: "s1-a", text: nil, by: .person), Self.context())
        #expect(picked.phase == .building && effects.contains(.startStep(.build, suggestionID: "s1")))
        // The same pick again sees a cycle that is no longer picking.
        #expect(throws: LoopCycles.Refusal.self) {
            try LoopCycles.control(picked, revision: picked.revision, .pick(optionID: "s1-a", text: nil, by: .person), Self.context())
        }
    }

    @Test func aPullRequestClosedUnmergedReflectsAsRejected() throws {
        let cycle = try Self.picking()
        let (reflecting, effects) = try Self.run(cycle, [
            .pick(optionID: "s1-b", text: nil, by: .person),
            .stepStarted(.build, agentID: Self.builder, suggestionID: "s1"),
            .pullRequest(url: Self.pr, state: .open),
            .settled(Self.builder),
            .pullRequest(url: Self.pr, state: .closed),
        ])
        #expect(reflecting.phase == .reflecting && reflecting.prState == .closed)
        #expect(effects.contains(.startStep(.reflect, suggestionID: nil)), "Reflect starts at once for a closed pull request")
        let (done, _) = try Self.run(reflecting, [.stepStarted(.reflect, agentID: Self.reflector, suggestionID: nil),
                                                  .reflected(LoopReflection(outcome: .helped, lesson: "Caching wasn't wanted here."), by: Self.reflector)])
        #expect(done.phase == .done && done.reflection?.outcome == .rejected)
    }

    @Test func aMergeReflectsAfterTheNextReadingOrADayLater() throws {
        let cycle = try Self.picking()
        let (merged, _) = try Self.run(cycle, [.pick(optionID: "s1-b", text: nil, by: .person),
                                               .stepStarted(.build, agentID: Self.builder, suggestionID: "s1"),
                                               .pullRequest(url: Self.pr, state: .merged)])
        #expect(merged.phase == .reflecting && merged.prChangedAt == 1_000)
        #expect(try Self.run(merged, [.tick]).1.isEmpty, "nothing until a reading or a day")
        #expect(try Self.run(merged, [.reading(LoopReading(at: 1_500, value: 288))]).1 == [.startStep(.reflect, suggestionID: nil)])
        let later = Self.context(now: 1_000 + LoopCycles.reflectWait)
        #expect(try Self.run(merged, [.tick], later).1 == [.startStep(.reflect, suggestionID: nil)])
    }

    @Test func aSuggestWithNothingToDoEndsTheCycle() throws {
        let (start, _) = LoopCycles.start(number: 3, trigger: "Scheduled run", now: 900)
        let (cycle, effects) = try Self.run(start, [.stepStarted(.suggest, agentID: Self.suggester, suggestionID: nil), .suggested([], by: Self.suggester)])
        #expect(cycle.phase == .nothingToDo && cycle.endedAt == 1_000)
        #expect(!effects.contains { if case .startStep = $0 { true } else { false } })
    }

    @Test(arguments: [LoopCycle.PRState.merged, .closed])
    func aStoppedCyclesPullRequestStillEnds(_ end: LoopCycle.PRState) throws {
        let cycle = try Self.picking()
        let (stopped, _) = try Self.run(cycle, [.pick(optionID: "s1-b", text: nil, by: .person),
                                                .stepStarted(.build, agentID: Self.builder, suggestionID: "s1"),
                                                .pullRequest(url: Self.pr, state: .open),
                                                .stop])
        #expect(stopped.phase == .stopped && stopped.prState == .open)
        let (ended, effects) = try Self.run(stopped, [.pullRequest(url: Self.pr, state: end)])
        #expect(ended.phase == .stopped && ended.prState == end)
        #expect(!effects.contains { if case .startStep = $0 { true } else { false } })
        #expect(try Self.run(stopped, [.pullRequest(url: Self.pr + "9", state: end)]).0 == stopped)
    }

    @Test func aStepThatSettlesWithoutItsReportFailsAndAsks() throws {
        let (start, _) = LoopCycles.start(number: 3, trigger: nil, now: 900)
        let (cycle, effects) = try Self.run(start, [.stepStarted(.suggest, agentID: Self.suggester, suggestionID: nil), .settled(Self.suggester)])
        #expect(cycle.steps.first?.state == .failed && cycle.phase == .suggesting)
        #expect(effects.contains { if case .notify(.guardrail, _, _) = $0 { true } else { false } })
        #expect(throws: LoopCycles.Refusal.self, "a report after the step failed is not heard") {
            try LoopCycles.next(cycle, .suggested([], by: Self.suggester), Self.context())
        }
        let (retried, again) = try LoopCycles.next(cycle, .retry(.suggest), Self.context())
        #expect(retried.phase == .suggesting && again == [.startStep(.suggest, suggestionID: nil)])
    }

    @Test func retryKeepsTheOldAdmissionFailureAndFencesLateReceipts() throws {
        let (start, _) = LoopCycles.start(number: 1, trigger: nil, now: 900)
        let old = Self.suggester, next = AgentID()
        let rejected = AutomationStartup(phase: .admissionFailed, delivery: .notSent, recovery: .editModel)
        let (waiting, _) = try Self.run(start, [
            .stepStarted(.suggest, agentID: old, suggestionID: nil), .startup(old, rejected, failure: "unavailable"),
            .retry(.suggest), .stepStarted(.suggest, agentID: next, suggestionID: nil),
            .startup(next, .init(phase: .pending)), .startup(next, .init(phase: .needsInput)),
            .startup(old, .init(phase: .active, delivery: .confirmed))
        ])
        #expect(waiting.steps.first?.startup == rejected)
        #expect(waiting.steps.last?.state == .needsYou && waiting.steps.last?.startup?.phase == .needsInput)
        let (finished, _) = try Self.run(waiting, [
            .startup(next, .init(phase: .pending)), .startup(next, .init(phase: .active, delivery: .confirmed)),
            .settled(next)
        ])
        #expect(finished.steps.last?.state == .failed)
        #expect(finished.steps.last?.startup?.phase == .active)
        #expect(try JSONDecoder().decode(LoopCycle.self, from: JSONEncoder().encode(finished)) == finished)
    }

    @Test func aReportFromAnotherThreadIsRefused() throws {
        let (start, _) = LoopCycles.start(number: 3, trigger: nil, now: 900)
        let (cycle, _) = try Self.run(start, [.stepStarted(.suggest, agentID: Self.suggester, suggestionID: nil)])
        let error = #expect(throws: LoopCycles.Refusal.self) { try LoopCycles.next(cycle, .suggested([], by: Self.solver), Self.context()) }
        #expect(error?.code == "not_your_step")
    }

    @Test func goingOverTheTokenBudgetFailsTheStepStopsItsThreadAndAsks() throws {
        let (start, _) = LoopCycles.start(number: 3, trigger: nil, now: 900)
        let tight = Self.context(Self.spec(tokens: 100_000))
        let (cycle, effects) = try Self.run(start, [.stepStarted(.suggest, agentID: Self.suggester, suggestionID: nil),
                                                    .usage(Self.suggester, tokens: 120_000)], tight)
        #expect(cycle.tokens == 120_000 && cycle.steps.first?.state == .failed)
        #expect(cycle.steps.first?.failure?.contains("budget") == true)
        #expect(effects.contains(.stopThread(Self.suggester)))
        #expect(effects.contains { if case .notify(.guardrail, _, _) = $0 { true } else { false } })

        let error = #expect(throws: LoopCycles.Refusal.self, "a retry would fail at once") {
            try LoopCycles.next(cycle, .retry(.suggest), tight)
        }
        #expect(error?.message == "Cycle 3 used its 100K tokens. Raise Tokens a cycle in the loop's limits, then retry.")
        let raised = try LoopCycles.next(cycle, .retry(.suggest), Self.context(Self.spec(tokens: 200_000)))
        #expect(raised.1 == [.startStep(.suggest, suggestionID: nil)])
    }

    @Test func aStepsTimeDoesNotCountItsWaitForAnAnswer() throws {
        let (start, _) = LoopCycles.start(number: 3, trigger: nil, now: 900)
        let (working, _) = try Self.run(start, [.stepStarted(.suggest, agentID: Self.suggester, suggestionID: nil)])
        let (asking, _) = try Self.run(working, [.asks(Self.suggester)])
        let morning = Self.context(now: 1_000 + 30_000)
        let (waited, quiet) = try Self.run(asking, [.tick], morning)
        #expect(waited.steps.first?.state == .needsYou && quiet.isEmpty, "a question waits however long it takes")
        let (answered, _) = try Self.run(waited, [.works(Self.suggester)], morning)
        #expect(answered.steps.first?.startedAt == 31_000 && answered.steps.first?.askedAt == nil)
        #expect(try Self.run(answered, [.tick], Self.context(now: 31_000 + 7_200)).0.steps.first?.state == .running)
        #expect(try Self.run(answered, [.tick], Self.context(now: 31_000 + 7_201)).0.steps.first?.state == .failed)
    }

    @Test func aBuildThatSettlesWithItsQuestionGoneTimesOutAgain() throws {
        let cycle = try Self.picking()
        let (asking, _) = try Self.run(cycle, [.pick(optionID: "s1-b", text: nil, by: .person),
                                               .stepStarted(.build, agentID: Self.builder, suggestionID: "s1"),
                                               .asks(Self.builder)])
        let (settled, _) = try Self.run(asking, [.settled(Self.builder)], Self.context(now: 31_000))
        let step = try #require(settled.steps.last)
        #expect(step.state == .running && step.startedAt == 31_000 && step.askedAt == nil)
        #expect(try Self.run(settled, [.tick], Self.context(now: 31_000 + 7_201)).0.steps.last?.state == .failed)
    }

    @Test func aStepsTimeDoesNotCountTheMacsSleep() throws {
        let (start, _) = LoopCycles.start(number: 3, trigger: nil, now: 900)
        let (working, _) = try Self.run(start, [.stepStarted(.suggest, agentID: Self.suggester, suggestionID: nil)])
        let woke = Self.context(now: 1_000 + 10_800)
        let (kept, effects) = try Self.run(working, [.slept(10_800), .tick], woke)
        #expect(kept.steps.first?.state == .running && kept.steps.first?.startedAt == 11_800 && effects.isEmpty)

        // Asleep while it waited for an answer: the sleep comes off once.
        let (asking, _) = try Self.run(working, [.asks(Self.suggester)])
        let (answered, _) = try Self.run(asking, [.slept(10_800), .works(Self.suggester)], woke)
        #expect(answered.steps.first?.startedAt == 11_800)
    }

    @Test func closingASolutionsThreadReopensItsSuggestionAndOffersWhatWasSolved() throws {
        let (start, _) = LoopCycles.start(number: 3, trigger: nil, now: 900)
        let other = AgentID(rawValue: "other-solutions-thread")
        let (solving, _) = try Self.run(start, [.stepStarted(.suggest, agentID: Self.suggester, suggestionID: nil),
                                                .suggested(Self.suggestions, by: Self.suggester),
                                                .stepStarted(.solutions, agentID: other, suggestionID: "s1"),
                                                .stepStarted(.solutions, agentID: Self.solver, suggestionID: "s2"),
                                                .solved(Self.options, by: Self.solver)], Self.context(Self.spec(explore: .all)))
        let (cycle, _) = try Self.run(solving, [.gone(other)], Self.context(Self.spec(explore: .all)))
        #expect(cycle.phase == .picking)
        #expect(cycle.suggestions.map(\.state) == [.open, .solved])

        let (alone, effects) = try Self.run(start, [.stepStarted(.suggest, agentID: Self.suggester, suggestionID: nil),
                                                    .suggested(Self.suggestions, by: Self.suggester),
                                                    .stepStarted(.solutions, agentID: Self.solver, suggestionID: "s1"),
                                                    .gone(Self.solver)])
        #expect(alone.phase == .solving && alone.suggestions.map(\.state) == [.open, .open], "nothing to pick yet")
        #expect(!effects.contains { if case .notify = $0 { true } else { false } })

        // Dismissed after its thread was closed: a retry must not bring it back.
        let (dismissed, _) = try Self.run(alone, [.dismiss(suggestionID: "s1", reason: nil)])
        #expect(throws: LoopCycles.Refusal.self) { try LoopCycles.next(dismissed, .retry(.solutions), Self.context()) }
    }

    @Test func aRestartInterruptsLiveStepsAndKeepsAPendingPick() throws {
        let (start, _) = LoopCycles.start(number: 3, trigger: nil, now: 900)
        let (working, _) = try Self.run(start, [.stepStarted(.suggest, agentID: Self.suggester, suggestionID: nil)])
        let (interrupted, effects) = try LoopCycles.next(working, .restarted, Self.context())
        #expect(interrupted.phase == .interrupted && interrupted.steps.first?.state == .interrupted)
        #expect(effects.isEmpty, "unattended work never resumes on its own")

        var picking = try Self.picking()
        // A second Solutions thread still live when the host stopped.
        picking.steps.append(LoopStepRecord(step: .solutions, agentID: Self.solver, suggestionID: "s2", state: .running, startedAt: 950))
        let (kept, _) = try LoopCycles.next(picking, .restarted, Self.context())
        #expect(kept.phase == .picking && kept.steps.last?.state == .interrupted)
        let (built, _) = try LoopCycles.next(kept, .pick(optionID: "s1-b", text: nil, by: .person), Self.context())
        #expect(built.phase == .building, "the pick still works after the restart")
    }

    @Test func buildWaitsWhileTheLoopHasItsLimitOfOpenPullRequests() throws {
        let cycle = try Self.picking()
        let error = #expect(throws: LoopCycles.Refusal.self) {
            try LoopCycles.next(cycle, .pick(optionID: "s1-b", text: nil, by: .person), Self.context(openPRs: 2))
        }
        #expect(error?.code == "pr_cap")
    }
}
