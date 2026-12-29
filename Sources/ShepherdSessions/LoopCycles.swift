import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// A Goal loop's cycle as a state machine: what an event does to a cycle, and what the host must
/// then do (`Effect`). Pure, so every rule is testable without a thread; `SessionServer+Loops`
/// feeds it events from step threads, people and pull requests, and runs its effects.
///
/// The cycle goes Suggest → Solutions (the top suggestion, or every one) → Pick (a person, or the
/// recommended option when the loop builds without asking) → Build (stops at an open pull request)
/// → Reflect (after the pull request merges or closes). A step that settles without its report, runs
/// past its time, or takes the cycle past its token budget fails, and the cycle waits on a person
/// (Retry step or Stop). A restart interrupts live steps; a cycle waiting on a person survives it.
enum LoopCycles {
    /// What the next step depends on besides the cycle.
    struct Context {
        /// The loop's name, for notifications.
        var name: String
        var spec: LoopSpec
        /// Seconds since 1970.
        var now: Double
        /// Pull requests the loop's cycles have open.
        var openPRs: Int = 0
        /// The latest metric value, for a metric done check.
        var latestValue: Double?
    }

    enum Event: Equatable {
        /// A step's thread is being started (its id reserved before the thread exists).
        case stepStarted(LoopStep, agentID: AgentID, suggestionID: String?)
        /// A step that waited for room under the loop's threads at once starts its thread now.
        case launched(AgentID)
        /// The step's thread couldn't start, or the host gave up on it.
        case stepFailed(AgentID, reason: String)
        case cleanupRequired(AgentID, instructions: String)
        /// Session-fenced by the caller. A retry uses a new step agent.
        case startup(AgentID, AutomationStartup, failure: String? = nil, blocked: Bool = false)
        /// The step's thread runs on another Mac of the Fleet (`fleet.dispatch.loop.v1`), named for the cycle.
        case placed(AgentID, host: String)
        /// `loop_suggest` from the Suggest thread.
        case suggested([LoopSuggestion], by: AgentID)
        /// `loop_options` from a Solutions thread.
        case solved([LoopOption], by: AgentID)
        /// `loop_reflect` from the Reflect thread.
        case reflected(LoopReflection, by: AgentID)
        /// A step's turn ended (or its pi stopped).
        case settled(AgentID)
        /// A step's thread asks a question.
        case asks(AgentID)
        /// A step's thread works again.
        case works(AgentID)
        /// A step's thread was closed.
        case gone(AgentID)
        /// A step's thread has used `tokens` in all.
        case usage(AgentID, tokens: Int)
        /// The clock: step time budgets and the wait after a merge.
        case tick
        /// The Mac slept this many seconds since the last tick; no step worked through them.
        case slept(Double)
        /// A Build thread settled and no pull request showed up.
        case noPullRequest(AgentID)
        case pick(optionID: String?, text: String?, by: LoopPick.By)
        case explore(suggestionID: String)
        case dismiss(suggestionID: String, reason: String?)
        case retry(LoopStep)
        case stop
        /// The Build thread's pull request, as last seen.
        case pullRequest(url: String, state: LoopCycle.PRState)
        /// A metric reading (`AutomationTriggers.Host.loopReading`).
        case reading(LoopReading)
        /// The host started again: live steps are over.
        case restarted
    }

    enum Effect: Equatable {
        case startStep(LoopStep, suggestionID: String?)
        case stopThread(AgentID)
        case notify(AutomationNotifyKind, title: String, body: String)
        case journal(LoopJournalEntry.Kind, text: String, detail: String? = nil)
        /// The goal was met and the loop stops after it (`LoopAfterDone.stop`): its triggers pause.
        case pauseLoop
    }

    /// A control or report the cycle can't take, in words for the person or model that sent it.
    struct Refusal: Error, Equatable, CustomStringConvertible {
        var code: String
        var message: String
        init(_ code: String, _ message: String) {
            self.code = code
            self.message = message
        }
        var description: String { message }
    }

    /// How long Reflect waits after a merge for a reading, or at all without a metric.
    static let reflectWait: Double = 24 * 3600
    static let suggestionLimit = 3
    static let optionCounts = 2...3

    /// A new cycle: it starts with Suggest.
    static func start(number: Int, trigger: String?, now: Double) -> (LoopCycle, [Effect]) {
        let cycle = LoopCycle(number: number, revision: 1, trigger: trigger, startedAt: now, phase: .suggesting)
        return (cycle, [.journal(.cycleStarted, text: "Cycle \(number) started", detail: trigger),
                        .startStep(.suggest, suggestionID: nil)])
    }

    /// The checks a step's report must pass, here and on a Mac that runs the step for this one (`FleetDispatchLoop.swift`).
    static func check(suggestions list: [LoopSuggestion]) throws(Refusal) {
        guard list.count <= suggestionLimit else {
            throw Refusal("invalid_report", "Give at most \(suggestionLimit) suggestions, the most valuable first.")
        }
        guard list.allSatisfy({ !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw Refusal("invalid_report", "Every suggestion needs a title.")
        }
    }

    static func check(options list: [LoopOption]) throws(Refusal) {
        guard optionCounts.contains(list.count) else {
            throw Refusal("invalid_report", "Give 2 or 3 options, each a different way to act on the suggestion.")
        }
        guard list.allSatisfy({ !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw Refusal("invalid_report", "Every option needs a title.")
        }
    }

    static func check(reflection: LoopReflection) throws(Refusal) {
        guard !reflection.lesson.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Refusal("invalid_report", "Write the lesson: one paragraph on what this cycle taught the loop.")
        }
    }

    /// Before Pick: a loop keeps at most one such cycle; later events wait.
    static func isBeforePick(_ cycle: LoopCycle) -> Bool {
        [.suggesting, .solving, .picking].contains(cycle.phase)
    }

    /// A person's control (pick, explore, dismiss, retry, stop), fenced by the revision they saw.
    static func control(_ cycle: LoopCycle, revision: UInt64, _ event: Event, _ context: Context) throws(Refusal) -> (LoopCycle, [Effect]) {
        guard cycle.revision == revision else {
            throw Refusal(RemoteAutomationRequest.staleRevisionCode, "The cycle changed since you looked; read it again.")
        }
        return try next(cycle, event, context)
    }

    /// The cycle after `event`, and what the host must do. Revision goes up on any change.
    static func next(_ cycle: LoopCycle, _ event: Event, _ context: Context) throws(Refusal) -> (LoopCycle, [Effect]) {
        var machine = Machine(cycle: cycle, context: context)
        try machine.apply(event)
        var next = machine.cycle
        if next != cycle { next.revision = cycle.revision + 1 }
        return (next, machine.effects)
    }

    private struct Machine {
        var cycle: LoopCycle
        let context: Context
        var effects: [Effect] = []

        var now: Double { context.now }
        var spec: LoopSpec { context.spec }
        var title: String { "\(context.name) · Cycle \(cycle.number)" }

        static func isLive(_ step: LoopStepRecord) -> Bool { step.state == .running || step.state == .needsYou }

        func index(of agent: AgentID) -> Int? { cycle.steps.lastIndex { $0.agentID == agent } }

        /// The live step `agent` runs, which must be `step`: a report from anywhere else is refused.
        func reporting(_ agent: AgentID, _ step: LoopStep) throws(Refusal) -> Int {
            guard let i = index(of: agent), cycle.steps[i].step == step else {
                throw Refusal("not_your_step", "Only cycle \(cycle.number)'s \(step.rawValue) thread can send this.")
            }
            guard Self.isLive(cycle.steps[i]), !cycle.phase.isEnded else {
                throw Refusal("step_over", "Cycle \(cycle.number)'s \(step.rawValue) step is over, so nothing was recorded.")
            }
            return i
        }

        mutating func finish(_ i: Int, _ state: LoopStepRecord.State, failure: String? = nil) {
            cycle.steps[i].state = state
            cycle.steps[i].endedAt = now
            cycle.steps[i].failure = failure
        }

        /// The step failed: the cycle waits on a person (Retry step or Stop).
        mutating func fail(_ i: Int, _ reason: String, stop: Bool = false) {
            let step = cycle.steps[i]
            finish(i, .failed, failure: reason)
            if stop, let agent = step.agentID { effects.append(.stopThread(agent)) }
            effects.append(.notify(.guardrail, title: title, body: "\(LoopWords.title(step.step)) needs you: \(reason)."))
        }

        mutating func end(_ phase: LoopCycle.Phase) {
            cycle.phase = phase
            cycle.endedAt = now
        }

        mutating func startStep(_ step: LoopStep, suggestionID: String? = nil) {
            effects.append(.startStep(step, suggestionID: suggestionID))
        }

        mutating func apply(_ event: Event) throws(Refusal) {
            switch event {
            case .stepStarted(let step, let agent, let suggestionID):
                cycle.steps.append(LoopStepRecord(step: step, agentID: agent, suggestionID: suggestionID, state: .running, startedAt: now))

            case .launched(let agent):
                // Its time budget counts from here.
                guard let i = index(of: agent), Self.isLive(cycle.steps[i]) else { return }
                cycle.steps[i].startedAt = now

            case .startup(let agent, let evidence, let failure, let blocked):
                guard let i = index(of: agent) else { return }
                let previous = cycle.steps[i].startup?.phase
                guard previous != .active, previous != .handled, previous != .failed,
                      previous != .admissionFailed, previous != .cancelled else { return }
                let live = Self.isLive(cycle.steps[i])
                // A fast report can settle the step before its receipt drains.
                guard live || evidence.delivery == .confirmed else { return }
                cycle.steps[i].startup = evidence
                guard live else { return }
                if let failure {
                    fail(i, failure)
                } else if evidence.phase == .needsInput {
                    try apply(.asks(agent))
                } else if !blocked {
                    try apply(.works(agent))
                }

            case .cleanupRequired(let agent, let instructions):
                // Provisioning already recorded the failure. Rollback learned
                // about the retained checkout later, possibly after a retry.
                guard let i = index(of: agent), cycle.steps[i].state == .failed,
                      cycle.steps[i].failure?.contains(instructions) != true else { return }
                cycle.steps[i].failure = [cycle.steps[i].failure, instructions].compactMap { $0 }.joined(separator: "\n")

            case .stepFailed(let agent, let reason):
                guard let i = index(of: agent), Self.isLive(cycle.steps[i]) else { return }
                fail(i, reason)

            case .placed(let agent, let host):
                guard let i = index(of: agent), Self.isLive(cycle.steps[i]) else { return }
                cycle.steps[i].host = host

            case .suggested(let list, let agent):
                let i = try reporting(agent, .suggest)
                try LoopCycles.check(suggestions: list)
                cycle.suggestions = list.enumerated().map { k, s in
                    var s = s
                    s.id = "s\(k + 1)"
                    s.state = .open
                    s.dismissReason = nil
                    return s
                }
                finish(i, .done)
                for s in cycle.suggestions { effects.append(.journal(.suggestion, text: s.title, detail: s.impact.isEmpty ? nil : s.impact)) }
                guard !cycle.suggestions.isEmpty else { return end(.nothingToDo) }
                cycle.phase = .solving
                let explored = spec.explore == .all ? cycle.suggestions.indices : cycle.suggestions.indices.prefix(1)
                for k in explored {
                    cycle.suggestions[k].state = .exploring
                    startStep(.solutions, suggestionID: cycle.suggestions[k].id)
                }

            case .solved(let list, let agent):
                let i = try reporting(agent, .solutions)
                try LoopCycles.check(options: list)
                let suggestionID = cycle.steps[i].suggestionID ?? ""
                let recommended = list.firstIndex(where: \.recommended) ?? 0
                let options = list.enumerated().map { k, o in
                    var o = o
                    let letter = String(UnicodeScalar(UInt8(65 + k)))
                    o.letter = letter
                    o.id = "\(suggestionID)-\(letter.lowercased())"
                    o.suggestionID = suggestionID
                    o.recommended = k == recommended
                    return o
                }
                cycle.options.removeAll { $0.suggestionID == suggestionID }
                cycle.options += options
                if let k = cycle.suggestions.firstIndex(where: { $0.id == suggestionID }), cycle.suggestions[k].state != .dismissed {
                    cycle.suggestions[k].state = .solved
                }
                finish(i, .done)
                afterSolutions()

            case .reflected(let reflection, let agent):
                let i = try reporting(agent, .reflect)
                try LoopCycles.check(reflection: reflection)
                var reflection = reflection
                // A pull request closed unmerged was rejected, whatever the thread concluded.
                if cycle.prState == .closed { reflection.outcome = .rejected }
                // A metric done check is the host's to judge, from the reading.
                if case .metric = spec.doneCheck, let metric = spec.metric, let value = context.latestValue {
                    reflection.goalMet = metric.meets(value)
                    reflection.after = reflection.after ?? value
                }
                cycle.reflection = reflection
                finish(i, .done)
                effects.append(.journal(.lesson, text: reflection.lesson, detail: reflection.outcome.rawValue))
                if reflection.goalMet {
                    // A metric's goal state is the trigger clock's: it notes and announces a met goal from the reading.
                    if spec.doneCheck != .metric {
                        effects.append(.journal(.goalMet, text: "Goal met", detail: spec.goal))
                        effects.append(.notify(.goalMet, title: context.name, body: "Goal met: \(spec.goal)"))
                    }
                    if spec.afterDone == .stop { effects.append(.pauseLoop) }
                }
                end(.done)

            case .settled(let agent):
                guard let i = index(of: agent), Self.isLive(cycle.steps[i]) else { return }
                switch cycle.steps[i].step {
                case .build:
                    // A pull request may show up a moment after the turn; the host waits for it (`noPullRequest`).
                    guard cycle.pullRequestURL != nil else {
                        // Its pi went with the question open: nothing asks any more, so its time limit counts again.
                        if cycle.steps[i].state == .needsYou {
                            cycle.steps[i].state = .running
                            if let asked = cycle.steps[i].askedAt { cycle.steps[i].startedAt += now - asked }
                            cycle.steps[i].askedAt = nil
                        }
                        return
                    }
                    finish(i, .done)
                    if cycle.phase == .building { cycle.phase = .reviewing }
                default:
                    fail(i, "it ended without its report")
                }

            case .noPullRequest(let agent):
                guard let i = index(of: agent), cycle.steps[i].step == .build, Self.isLive(cycle.steps[i]),
                      cycle.pullRequestURL == nil else { return }
                fail(i, "it ended without opening a pull request")

            case .asks(let agent):
                guard let i = index(of: agent), cycle.steps[i].state == .running else { return }
                cycle.steps[i].state = .needsYou
                cycle.steps[i].askedAt = now

            case .works(let agent):
                guard let i = index(of: agent), cycle.steps[i].state == .needsYou else { return }
                cycle.steps[i].state = .running
                if let asked = cycle.steps[i].askedAt { cycle.steps[i].startedAt += now - asked }
                cycle.steps[i].askedAt = nil

            case .gone(let agent):
                guard let i = index(of: agent), Self.isLive(cycle.steps[i]) else { return }
                if cycle.steps[i].step == .build, cycle.pullRequestURL != nil {
                    finish(i, .done)
                } else {
                    finish(i, .stopped, failure: "its thread was closed")
                    guard cycle.steps[i].step == .solutions else { return }
                    // Its suggestion can be explored again, and the ones already solved can be picked.
                    if let k = cycle.suggestions.firstIndex(where: { $0.id == cycle.steps[i].suggestionID }),
                       cycle.suggestions[k].state == .exploring {
                        cycle.suggestions[k].state = .open
                    }
                    afterSolutions()
                }

            case .usage(let agent, let tokens):
                guard let i = index(of: agent), tokens > cycle.steps[i].tokens else { return }
                cycle.steps[i].tokens = tokens
                cycle.tokens = cycle.steps.reduce(0) { $0 + $1.tokens }
                if cycle.tokens > spec.budget.tokensPerCycle, Self.isLive(cycle.steps[i]) {
                    fail(i, "the cycle went past its budget of \(spec.budget.tokensPerCycle) tokens", stop: true)
                }

            case .tick:
                // A step waiting on a person isn't working, so only running ones time out.
                for i in cycle.steps.indices where cycle.steps[i].state == .running
                    && now - cycle.steps[i].startedAt > Double(spec.budget.stepSeconds) {
                    fail(i, "it ran past its \(spec.budget.stepSeconds / 60) minutes", stop: true)
                }
                if waitingToReflect, let merged = cycle.prChangedAt, now - merged >= LoopCycles.reflectWait {
                    startStep(.reflect)
                }

            case .slept(let seconds):
                for i in cycle.steps.indices where Self.isLive(cycle.steps[i]) {
                    cycle.steps[i].startedAt = min(cycle.steps[i].startedAt + seconds, now)
                    // The wait `works` adds back must not count the sleep twice.
                    cycle.steps[i].askedAt = cycle.steps[i].askedAt.map { min($0 + seconds, now) }
                }

            case .pick(let optionID, let text, let by):
                guard cycle.phase == .picking else {
                    throw Refusal(RemoteAutomationRequest.notPickingCode, "Cycle \(cycle.number) isn't waiting for a pick.")
                }
                let option = optionID.flatMap { id in cycle.options.first { $0.id == id } }
                if optionID != nil {
                    guard let option, cycle.suggestions.first(where: { $0.id == option.suggestionID })?.state != .dismissed else {
                        throw Refusal("no_such_option", "That option is no longer offered.")
                    }
                } else if text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
                    throw Refusal("invalid_pick", "Pick an option, or say in your own words what to build.")
                }
                guard context.openPRs < spec.budget.openPRs else {
                    throw Refusal("pr_cap", "The loop has \(context.openPRs) pull request\(context.openPRs == 1 ? "" : "s") open, its limit. "
                        + "Merge or close one, then pick again.")
                }
                cycle.pick = LoopPick(optionID: option?.id, text: text, by: by, at: now)
                let what = option.map { "\($0.letter) · \($0.title)" } ?? (text ?? "")
                effects.append(.journal(.pick, text: what, detail: by == .auto ? "built without asking" : "picked by you"))
                cycle.phase = .building
                startStep(.build, suggestionID: option?.suggestionID)

            case .explore(let suggestionID):
                guard cycle.phase == .solving || cycle.phase == .picking else {
                    throw Refusal("not_exploring", "Cycle \(cycle.number) can't explore another suggestion now.")
                }
                guard let k = cycle.suggestions.firstIndex(where: { $0.id == suggestionID }), cycle.suggestions[k].state == .open else {
                    throw Refusal("no_such_suggestion", "That suggestion isn't waiting to be explored.")
                }
                cycle.suggestions[k].state = .exploring
                cycle.phase = .solving
                startStep(.solutions, suggestionID: suggestionID)

            case .dismiss(let suggestionID, let reason):
                guard cycle.phase == .solving || cycle.phase == .picking else {
                    throw Refusal("not_dismissing", "Cycle \(cycle.number)'s suggestions can't be dismissed now.")
                }
                guard let k = cycle.suggestions.firstIndex(where: { $0.id == suggestionID }), cycle.suggestions[k].state != .dismissed,
                      cycle.suggestions[k].state != .exploring else {
                    throw Refusal("no_such_suggestion", "That suggestion can't be dismissed.")
                }
                let reason = reason?.trimmingCharacters(in: .whitespacesAndNewlines)
                cycle.suggestions[k].state = .dismissed
                cycle.suggestions[k].dismissReason = reason?.isEmpty == false ? reason : nil
                effects.append(.journal(.dismissal, text: cycle.suggestions[k].title, detail: cycle.suggestions[k].dismissReason))
                if cycle.suggestions.allSatisfy({ $0.state == .dismissed }) { return end(.nothingToDo) }
                afterSolutions()

            case .retry(let step):
                guard let i = cycle.steps.lastIndex(where: { $0.step == step }),
                      [.failed, .stopped, .interrupted].contains(cycle.steps[i].state) else {
                    throw Refusal("nothing_to_retry", "Cycle \(cycle.number) has no \(LoopWords.title(step)) step to retry.")
                }
                let suggestionID = cycle.steps[i].suggestionID
                guard !cycle.steps.contains(where: { $0.step == step && $0.suggestionID == suggestionID && Self.isLive($0) }) else {
                    throw Refusal("nothing_to_retry", "That step is already running.")
                }
                // Closing its thread reopened the suggestion, so a person may have dismissed it since.
                guard cycle.suggestions.first(where: { $0.id == suggestionID })?.state != .dismissed else {
                    throw Refusal("no_such_suggestion", "That suggestion isn't waiting to be explored.")
                }
                if cycle.phase.isEnded {
                    guard cycle.phase == .interrupted || cycle.phase == .failed else {
                        throw Refusal("cycle_over", "Cycle \(cycle.number) is over.")
                    }
                    cycle.endedAt = nil
                }
                // The budget counts every step, the failed one too, so a new thread would fail at its first usage.
                guard cycle.tokens < spec.budget.tokensPerCycle else {
                    throw Refusal("token_budget", "Cycle \(cycle.number) used its \(LoopWords.tokens(spec.budget.tokensPerCycle)) tokens. "
                        + "Raise Tokens a cycle in the loop's limits, then retry.")
                }
                switch step {
                case .suggest: cycle.phase = .suggesting
                case .solutions:
                    cycle.phase = .solving
                    if let k = cycle.suggestions.firstIndex(where: { $0.id == suggestionID }) { cycle.suggestions[k].state = .exploring }
                case .build: cycle.phase = .building
                case .reflect: cycle.phase = .reflecting
                case .pick, .run: throw Refusal("nothing_to_retry", "That step has no thread to retry.")
                }
                startStep(step, suggestionID: suggestionID)

            case .stop:
                guard !cycle.phase.isEnded else { throw Refusal("cycle_over", "Cycle \(cycle.number) is already over.") }
                for i in cycle.steps.indices where Self.isLive(cycle.steps[i]) {
                    finish(i, .stopped)
                    if let agent = cycle.steps[i].agentID { effects.append(.stopThread(agent)) }
                }
                end(.stopped)

            case .pullRequest(let url, let state):
                // A stopped cycle never resumes, but its pull request counts against the loop's limit until it ends.
                if cycle.phase == .stopped {
                    guard url == cycle.pullRequestURL, cycle.prState != .merged else { return }
                    switch state {
                    case .open: return
                    case .merged:
                        cycle.prState = .merged
                        effects.append(.journal(.prMerged, text: url))
                    case .closed:
                        guard cycle.prState != .closed else { return }
                        cycle.prState = .closed
                        effects.append(.journal(.prClosed, text: url))
                    }
                    cycle.prChangedAt = now
                    return
                }
                // Only a cycle that built has a pull request of its own.
                guard cycle.pick != nil, !(cycle.phase.isEnded && cycle.phase != .interrupted && cycle.phase != .failed) else { return }
                let build = cycle.steps.lastIndex { $0.step == .build }
                if cycle.pullRequestURL != url {
                    cycle.pullRequestURL = url
                    cycle.prState = .open
                    effects.append(.journal(.prOpened, text: url))
                    effects.append(.notify(.prOpened, title: title, body: "Opened \(url). It waits for your review: loops never merge."))
                    if let build, cycle.steps[build].state != .done {
                        cycle.steps[build].state = .done
                        cycle.steps[build].endedAt = cycle.steps[build].endedAt ?? now
                        cycle.steps[build].failure = nil
                    }
                    if [.building, .interrupted, .failed].contains(cycle.phase) {
                        cycle.phase = .reviewing
                        cycle.endedAt = nil
                    }
                }
                switch state {
                case .open:
                    break
                case .merged:
                    guard cycle.prState != .merged else { return }
                    cycle.prState = .merged
                    cycle.prChangedAt = now
                    effects.append(.journal(.prMerged, text: url))
                    cycle.phase = .reflecting
                case .closed:
                    guard cycle.prState != .closed, cycle.prState != .merged else { return }
                    cycle.prState = .closed
                    cycle.prChangedAt = now
                    effects.append(.journal(.prClosed, text: url))
                    cycle.phase = .reflecting
                    startStep(.reflect)
                }

            case .reading(let reading):
                if waitingToReflect, let merged = cycle.prChangedAt, reading.at >= merged, reading.value != nil {
                    startStep(.reflect)
                }

            case .restarted:
                var interrupted = false
                for i in cycle.steps.indices where Self.isLive(cycle.steps[i]) {
                    finish(i, .interrupted)
                    interrupted = true
                }
                // Waiting on a person (a pick, a review) isn't work, so it survives a restart.
                if interrupted, !cycle.phase.isEnded, cycle.phase != .picking, cycle.phase != .reviewing {
                    end(.interrupted)
                }
            }
        }

        /// Merged, and Reflect not started yet.
        var waitingToReflect: Bool {
            cycle.phase == .reflecting && cycle.prState == .merged && !cycle.steps.contains { $0.step == .reflect }
        }

        /// Every Solutions thread is done: the cycle waits for a pick, or builds the recommended option.
        mutating func afterSolutions() {
            guard cycle.phase == .solving || cycle.phase == .picking,
                  !cycle.steps.contains(where: { $0.step == .solutions && Self.isLive($0) }) else { return }
            let offered = cycle.options.filter { option in
                cycle.suggestions.first { $0.id == option.suggestionID }?.state == .solved
            }
            guard !offered.isEmpty else { return }
            cycle.phase = .picking
            let topic = cycle.suggestions.first { $0.id == offered[0].suggestionID }?.title ?? ""
            guard spec.pick == .recommended, let recommended = offered.first(where: \.recommended) ?? offered.first else {
                effects.append(.notify(.pick, title: title, body: "Pick one of \(offered.count) options for “\(topic)”."))
                return
            }
            guard context.openPRs < spec.budget.openPRs else {
                effects.append(.notify(.guardrail, title: title,
                                       body: "Build waits: the loop has \(context.openPRs) pull requests open, its limit. Merge or close one, then pick."))
                return
            }
            cycle.pick = LoopPick(optionID: recommended.id, by: .auto, at: now)
            effects.append(.journal(.pick, text: "\(recommended.letter) · \(recommended.title)", detail: "built without asking"))
            cycle.phase = .building
            startStep(.build, suggestionID: recommended.suggestionID)
        }
    }
}
