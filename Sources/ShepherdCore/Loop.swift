import Foundation

// Loops: an `Automation` with a `loop` section is a Goal loop, which works toward a goal in cycles
// (Suggest, Solutions, Pick, Build, Reflect), each step an ordinary thread. An automation without
// one is a Run loop and behaves exactly as automations always have. Code and wire names stay
// `Automation*`; the new concepts are `Loop*`.
//
// Every type here decodes missing fields with defaults, and an unknown enum value a newer build
// writes reads as a safe default, so a newer host never makes an older client drop a workspace.

/// A raw-valued enum a newer build may extend: an unknown value decodes as `fallback`.
public protocol LenientRawEnum: RawRepresentable, Codable where RawValue == String {
    static var fallback: Self { get }
}

extension LenientRawEnum {
    public init(from decoder: Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .fallback
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawValue)
    }
}

// MARK: - The definition

/// What makes an automation a Goal loop (`Automation.loop`).
public struct LoopSpec: Codable, Hashable, Sendable {
    /// The goal's longest text, in UTF-8 bytes.
    public static let goalLimit = 2 * 1024

    /// The outcome, in one or two sentences.
    public var goal: String
    /// The measured value the loop works on, if any.
    public var metric: LoopMetricSpec?
    /// What Suggest reads besides the metric.
    public var signals: [LoopSignalSource]
    /// Optional extra instructions per step, added to the loop's prompt.
    public var steps: LoopStepNotes
    public var doneCheck: LoopDoneCheck
    public var afterDone: LoopAfterDone
    /// Ask before building (default), or build the recommended option without asking.
    public var pick: LoopPickMode
    public var explore: LoopExplore
    public var budget: LoopBudget
    public var placement: LoopPlacement
    /// The MCP servers (by name) the loop reads and acts on: the only ones its step threads may use,
    /// and the ones an MCP metric or source may call.
    public var mcpServers: [String]
    /// The metric trigger: a reading that misses the target or worsens starts a cycle. Needs a metric.
    public var onSlip: Bool
    /// Start the next cycle when one ends, until done or the daily cap.
    public var continues: Bool
    /// The signal trigger: a signal (`loop_signal`, or new items from an MCP source) starts a cycle,
    /// not just waits in the inbox for the next one.
    public var onSignal: Bool
    /// A model and thinking level per step, over the loop's own (a cheap model for Suggest, say).
    public var stepModels: LoopStepModels
    /// Which of its servers' tools change things, and in which steps they may run.
    public var writes: LoopWritePolicy

    /// The defaults that depend on the metric follow it: a metric done check, keep watching and
    /// the metric trigger with one; the agent's judgment and stop without.
    public init(goal: String, metric: LoopMetricSpec? = nil, signals: [LoopSignalSource] = [.github(.all)],
                steps: LoopStepNotes = LoopStepNotes(), doneCheck: LoopDoneCheck? = nil, afterDone: LoopAfterDone? = nil,
                pick: LoopPickMode = .ask, explore: LoopExplore = .top, budget: LoopBudget = .default,
                placement: LoopPlacement = .thisMac, mcpServers: [String] = [], onSlip: Bool? = nil, continues: Bool = false,
                onSignal: Bool = false, stepModels: LoopStepModels = LoopStepModels(), writes: LoopWritePolicy = LoopWritePolicy()) {
        self.goal = goal
        self.metric = metric
        self.signals = signals
        self.steps = steps
        self.doneCheck = doneCheck ?? (metric == nil ? .agent : .metric)
        self.afterDone = afterDone ?? (metric == nil ? .stop : .keepWatching)
        self.pick = pick
        self.explore = explore
        self.budget = budget
        self.placement = placement
        self.mcpServers = mcpServers
        self.onSlip = onSlip ?? (metric != nil)
        self.continues = continues
        self.onSignal = onSignal
        self.stepModels = stepModels
        self.writes = writes
    }

    private enum CodingKeys: String, CodingKey {
        case goal, metric, signals, steps, doneCheck, afterDone, pick, explore, budget, placement, mcpServers, onSlip, continues
        case onSignal, stepModels, writes
    }

    /// The fields added with MCP sources are written only when set, so a loop saved without them
    /// reads back byte for byte as it did before.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(goal, forKey: .goal)
        try c.encodeIfPresent(metric, forKey: .metric)
        try c.encode(signals, forKey: .signals)
        try c.encode(steps, forKey: .steps)
        try c.encode(doneCheck, forKey: .doneCheck)
        try c.encode(afterDone, forKey: .afterDone)
        try c.encode(pick, forKey: .pick)
        try c.encode(explore, forKey: .explore)
        try c.encode(budget, forKey: .budget)
        try c.encode(placement, forKey: .placement)
        try c.encode(mcpServers, forKey: .mcpServers)
        try c.encode(onSlip, forKey: .onSlip)
        try c.encode(continues, forKey: .continues)
        if onSignal { try c.encode(onSignal, forKey: .onSignal) }
        if stepModels != LoopStepModels() { try c.encode(stepModels, forKey: .stepModels) }
        if writes != LoopWritePolicy() { try c.encode(writes, forKey: .writes) }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let metric = try? c.decodeIfPresent(LoopMetricSpec.self, forKey: .metric)
        self.init(goal: try c.decodeIfPresent(String.self, forKey: .goal) ?? "",
                  metric: metric,
                  signals: (try? c.decodeIfPresent([LoopSignalSource].self, forKey: .signals))?.filter { $0 != .unknown } ?? [.github(.all)],
                  steps: (try? c.decodeIfPresent(LoopStepNotes.self, forKey: .steps)) ?? LoopStepNotes(),
                  doneCheck: try? c.decodeIfPresent(LoopDoneCheck.self, forKey: .doneCheck),
                  afterDone: try? c.decodeIfPresent(LoopAfterDone.self, forKey: .afterDone),
                  pick: (try? c.decodeIfPresent(LoopPickMode.self, forKey: .pick)) ?? .ask,
                  explore: (try? c.decodeIfPresent(LoopExplore.self, forKey: .explore)) ?? .top,
                  budget: (try? c.decodeIfPresent(LoopBudget.self, forKey: .budget)) ?? .default,
                  placement: (try? c.decodeIfPresent(LoopPlacement.self, forKey: .placement)) ?? .thisMac,
                  mcpServers: (try? c.decodeIfPresent([String].self, forKey: .mcpServers)) ?? [],
                  onSlip: try? c.decodeIfPresent(Bool.self, forKey: .onSlip),
                  continues: (try? c.decodeIfPresent(Bool.self, forKey: .continues)) ?? false,
                  onSignal: (try? c.decodeIfPresent(Bool.self, forKey: .onSignal)) ?? false,
                  stepModels: (try? c.decodeIfPresent(LoopStepModels.self, forKey: .stepModels)) ?? LoopStepModels(),
                  writes: (try? c.decodeIfPresent(LoopWritePolicy.self, forKey: .writes)) ?? LoopWritePolicy())
    }

    /// The most cycles a day a loop that continues on its own may run.
    public static let continueCycleCap = 24

    /// The reason this definition can't be saved, nil when it can. The host enforces it.
    public var validationError: String? {
        let goal = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        if goal.isEmpty { return "A goal loop needs a goal." }
        if goal.utf8.count > Self.goalLimit { return "Keep the goal under 2 KB." }
        if let metric, let problem = metric.validationError { return problem }
        if onSlip, metric == nil { return "The metric trigger needs a metric." }
        switch doneCheck {
        case .metric where metric == nil: return "A metric done check needs a metric."
        case .command(let command) where command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
            return "The done check needs a command."
        default: break
        }
        if let problem = budget.validationError { return problem }
        if continues, budget.cyclesPerDay == 0 || budget.cyclesPerDay > Self.continueCycleCap {
            return "\"Continue\" needs a cycles-a-day cap of at most \(Self.continueCycleCap)."
        }
        for signal in signals {
            if case .command(let command) = signal, command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "A command signal needs a command."
            }
        }
        if mcpServers.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            return "Name each MCP server the loop may use."
        }
        // The host calls only servers the loop names, the same ones its steps may use.
        for call in mcpCalls {
            if let problem = call.validationError { return problem }
            if !names(call.server) { return "Add \(call.server) to the loop's MCP servers to read it." }
        }
        for signal in signals {
            if case .mcp(let source) = signal, let problem = source.validationError { return problem }
        }
        if let problem = stepModels.validationError { return problem }
        if let problem = writes.validationError { return problem }
        return nil
    }

    /// The MCP tool calls the host makes for this loop: its metric's and its sources'.
    public var mcpCalls: [LoopMCPCall] {
        var calls: [LoopMCPCall] = []
        if case .mcp(let call, _) = metric?.source { calls.append(call) }
        for signal in signals { if case .mcp(let source) = signal { calls.append(source.call) } }
        return calls
    }

    /// Whether the loop names `server` (pi treats `-` and `_` in a name alike).
    public func names(_ server: String) -> Bool {
        let key = LoopMCPCall.normalized(server)
        return mcpServers.contains { LoopMCPCall.normalized($0) == key }
    }
}

extension Automation {
    /// A Goal loop: the full cycle. Without a `loop` section an automation is a Run loop.
    public var isGoalLoop: Bool { loop != nil }

    /// The reason this automation's loop section can't be saved with the rest of it, nil when it
    /// can (or when it has none).
    public var loopValidationError: String? {
        guard let loop else { return nil }
        if projectID != nil { return "Project loops are run loops for now: a goal loop can't belong to a Project." }
        if let problem = loop.validationError { return problem }
        if trigger.isManual, !loop.onSlip, !loop.onSignal {
            return "A goal loop needs at least one trigger: a schedule, GitHub events, the metric or its signals."
        }
        if case .thread = destination { return "Only a run loop can send its runs to an existing thread." }
        return nil
    }
}

/// A measured value, read by the host on its own clock (no model, except for `agent`).
public struct LoopMetricSpec: Codable, Hashable, Sendable {
    public static let minimumInterval = 5 * 60
    public static let defaultInterval = 3600

    public enum Source: Codable, Hashable, Sendable {
        /// A shell command in the loop's folder; its last line is a number or `{"value": n}`.
        case command(String)
        /// A GitHub Actions workflow on the default branch, over its last `runs` runs.
        case ci(workflow: String, measure: CIMeasure, runs: Int)
        /// A GitHub search's result count.
        case githubCount(query: String)
        /// Read by the Reflect thread with its tools (`loop_metric`), for values with no command or API.
        case agent(description: String)
        /// A tool of one of the loop's MCP servers, called by the host: the number at `path` (a dot
        /// path into its JSON result, "total" or "data.count"), or without one the last number it answers.
        case mcp(LoopMCPCall, path: String?)

        private enum CodingKeys: String, CodingKey { case type, command, workflow, measure, runs, query, description, call, path }
        private enum Kind: String, Codable { case command, ci, githubCount, agent, mcp }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            switch try c.decode(Kind.self, forKey: .type) {
            case .command: self = .command(try c.decode(String.self, forKey: .command))
            case .ci:
                self = .ci(workflow: try c.decode(String.self, forKey: .workflow),
                           measure: try c.decodeIfPresent(CIMeasure.self, forKey: .measure) ?? .passRate,
                           runs: try c.decodeIfPresent(Int.self, forKey: .runs) ?? 20)
            case .githubCount: self = .githubCount(query: try c.decode(String.self, forKey: .query))
            case .agent: self = .agent(description: try c.decode(String.self, forKey: .description))
            case .mcp: self = .mcp(try c.decode(LoopMCPCall.self, forKey: .call), path: try c.decodeIfPresent(String.self, forKey: .path))
            }
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .command(let command):
                try c.encode(Kind.command, forKey: .type)
                try c.encode(command, forKey: .command)
            case .ci(let workflow, let measure, let runs):
                try c.encode(Kind.ci, forKey: .type)
                try c.encode(workflow, forKey: .workflow)
                try c.encode(measure, forKey: .measure)
                try c.encode(runs, forKey: .runs)
            case .githubCount(let query):
                try c.encode(Kind.githubCount, forKey: .type)
                try c.encode(query, forKey: .query)
            case .agent(let description):
                try c.encode(Kind.agent, forKey: .type)
                try c.encode(description, forKey: .description)
            case .mcp(let call, let path):
                try c.encode(Kind.mcp, forKey: .type)
                try c.encode(call, forKey: .call)
                try c.encodeIfPresent(path, forKey: .path)
            }
        }
    }

    public enum CIMeasure: String, Hashable, Sendable, LenientRawEnum {
        case passRate, medianDuration
        public static let fallback = CIMeasure.passRate
    }

    public enum Direction: String, Hashable, Sendable, LenientRawEnum {
        case lower, higher
        public static let fallback = Direction.lower
    }

    public var source: Source
    /// Shown after the value ("ms", "%", "issues").
    public var unit: String
    /// Which way is better.
    public var better: Direction
    public var target: Double
    /// Seconds between readings, at least `minimumInterval`.
    public var intervalSeconds: Int
    /// How far past the target (or the post-Reflect baseline) a reading must be to count as a slip.
    public var slipPercent: Double

    public init(source: Source, unit: String = "", better: Direction = .lower, target: Double,
                intervalSeconds: Int = LoopMetricSpec.defaultInterval, slipPercent: Double = 5) {
        self.source = source
        self.unit = unit
        self.better = better
        self.target = target
        self.intervalSeconds = intervalSeconds
        self.slipPercent = slipPercent
    }

    private enum CodingKeys: String, CodingKey { case source, unit, better, target, intervalSeconds, slipPercent }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        source = try c.decode(Source.self, forKey: .source)
        unit = try c.decodeIfPresent(String.self, forKey: .unit) ?? ""
        better = try c.decodeIfPresent(Direction.self, forKey: .better) ?? .lower
        target = try c.decode(Double.self, forKey: .target)
        intervalSeconds = try c.decodeIfPresent(Int.self, forKey: .intervalSeconds) ?? Self.defaultInterval
        slipPercent = try c.decodeIfPresent(Double.self, forKey: .slipPercent) ?? 5
    }

    /// Whether `value` meets the target.
    public func meets(_ value: Double) -> Bool {
        better == .lower ? value <= target : value >= target
    }

    public var validationError: String? {
        if !target.isFinite { return "The metric's target must be a number." }
        if intervalSeconds < Self.minimumInterval { return "Read the metric at most every 5 minutes." }
        if !(slipPercent > 0 && slipPercent <= 100) { return "A slip is 0.1% to 100% past the target." }
        switch source {
        case .command(let command) where command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
            return "The metric needs a command."
        case .ci(let workflow, _, let runs):
            if workflow.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "The metric needs a workflow." }
            if !(1...100).contains(runs) { return "Measure CI over 1 to 100 runs." }
        case .githubCount(let query) where query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
            return "The metric needs a GitHub search."
        case .agent(let description) where description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
            return "Describe what the agent should measure."
        default: break
        }
        return nil
    }
}

/// What Suggest reads besides the metric. Inbox files are always read.
public enum LoopSignalSource: Codable, Hashable, Sendable {
    case github(LoopGitHubSignals)
    /// A command whose output (64 KB at most) is attached as data.
    case command(String)
    /// A tool of one of the loop's MCP servers the host polls: each new item lands in the inbox.
    case mcp(LoopMCPSource)
    /// A kind a newer build wrote; dropped when read.
    case unknown

    private enum CodingKeys: String, CodingKey { case type, github, command, mcp }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "github": self = .github(try c.decodeIfPresent(LoopGitHubSignals.self, forKey: .github) ?? .all)
        case "command": self = .command(try c.decode(String.self, forKey: .command))
        case "mcp": self = (try? c.decode(LoopMCPSource.self, forKey: .mcp)).map(Self.mcp) ?? .unknown
        default: self = .unknown
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .github(let github):
            try c.encode("github", forKey: .type)
            try c.encode(github, forKey: .github)
        case .command(let command):
            try c.encode("command", forKey: .type)
            try c.encode(command, forKey: .command)
        case .mcp(let source):
            try c.encode("mcp", forKey: .type)
            try c.encode(source, forKey: .mcp)
        case .unknown:
            try c.encode("unknown", forKey: .type)
        }
    }
}

/// Which GitHub activity of the loop's repository Suggest reads.
public struct LoopGitHubSignals: Codable, Hashable, Sendable {
    public var issues: Bool
    public var pullRequests: Bool
    public var ciFailures: Bool
    /// Dependabot and code-scanning alerts.
    public var alerts: Bool
    /// Narrows issues and PRs ("label:bug").
    public var filter: String?

    public static let all = LoopGitHubSignals()

    public init(issues: Bool = true, pullRequests: Bool = true, ciFailures: Bool = true, alerts: Bool = true, filter: String? = nil) {
        self.issues = issues
        self.pullRequests = pullRequests
        self.ciFailures = ciFailures
        self.alerts = alerts
        self.filter = filter
    }

    private enum CodingKeys: String, CodingKey { case issues, pullRequests, ciFailures, alerts, filter }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        issues = try c.decodeIfPresent(Bool.self, forKey: .issues) ?? true
        pullRequests = try c.decodeIfPresent(Bool.self, forKey: .pullRequests) ?? true
        ciFailures = try c.decodeIfPresent(Bool.self, forKey: .ciFailures) ?? true
        alerts = try c.decodeIfPresent(Bool.self, forKey: .alerts) ?? true
        filter = try c.decodeIfPresent(String.self, forKey: .filter)
    }
}

/// Extra instructions for one step, after the loop's prompt. Nil adds nothing.
public struct LoopStepNotes: Codable, Hashable, Sendable {
    public var suggest: String?
    public var solutions: String?
    public var build: String?
    public var reflect: String?

    public init(suggest: String? = nil, solutions: String? = nil, build: String? = nil, reflect: String? = nil) {
        self.suggest = suggest
        self.solutions = solutions
        self.build = build
        self.reflect = reflect
    }
}

/// How a loop knows its goal is met.
public enum LoopDoneCheck: Codable, Hashable, Sendable {
    /// Reflect judges, with evidence.
    case agent
    /// A command that exits 0.
    case command(String)
    /// The metric's reading meets the target.
    case metric

    private enum CodingKeys: String, CodingKey { case type, command }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "command": self = .command(try c.decode(String.self, forKey: .command))
        case "metric": self = .metric
        default: self = .agent
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .agent: try c.encode("agent", forKey: .type)
        case .command(let command):
            try c.encode("command", forKey: .type)
            try c.encode(command, forKey: .command)
        case .metric: try c.encode("metric", forKey: .type)
        }
    }
}

public enum LoopAfterDone: String, Hashable, Sendable, LenientRawEnum {
    case stop
    /// Metric readings continue and a slip starts a cycle.
    case keepWatching
    public static let fallback = LoopAfterDone.stop
}

/// The Pick checkpoint. Auto-build is per loop and off by default.
public enum LoopPickMode: String, Hashable, Sendable, LenientRawEnum {
    /// Wait for a person's pick.
    case ask
    /// Build the recommended option without asking.
    case recommended
    public static let fallback = LoopPickMode.ask
}

public enum LoopExplore: String, Hashable, Sendable, LenientRawEnum {
    /// Solve the top suggestion only; the rest wait behind Explore.
    case top
    case all
    public static let fallback = LoopExplore.top
}

/// The guardrails a cycle runs under, enforced by the host. Threads at once is the
/// automation's own `limits.maxConcurrent`.
public struct LoopBudget: Codable, Hashable, Sendable {
    /// 6 cycles a day, 2 open loop PRs, 4M tokens a cycle (no daily token cap), 2 hours a step.
    public static let `default` = LoopBudget(cyclesPerDay: 6, openPRs: 2, tokensPerCycle: 4_000_000, stepSeconds: 7200)

    /// Zero removes the daily cap (not allowed with "Continue").
    public var cyclesPerDay: Int
    /// A cycle builds nothing while the loop has this many PRs open.
    public var openPRs: Int
    public var tokensPerCycle: Int
    public var stepSeconds: Int

    public init(cyclesPerDay: Int, openPRs: Int, tokensPerCycle: Int, stepSeconds: Int) {
        self.cyclesPerDay = cyclesPerDay
        self.openPRs = openPRs
        self.tokensPerCycle = tokensPerCycle
        self.stepSeconds = stepSeconds
    }

    private enum CodingKeys: String, CodingKey { case cyclesPerDay, openPRs, tokensPerCycle, stepSeconds }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cyclesPerDay = try c.decodeIfPresent(Int.self, forKey: .cyclesPerDay) ?? Self.default.cyclesPerDay
        openPRs = try c.decodeIfPresent(Int.self, forKey: .openPRs) ?? Self.default.openPRs
        tokensPerCycle = try c.decodeIfPresent(Int.self, forKey: .tokensPerCycle) ?? Self.default.tokensPerCycle
        stepSeconds = try c.decodeIfPresent(Int.self, forKey: .stepSeconds) ?? Self.default.stepSeconds
    }

    public var validationError: String? {
        if !(0...200).contains(cyclesPerDay) { return "Cycles a day must be 0 (no limit) or 1 to 200." }
        if !(1...10).contains(openPRs) { return "Open loop PRs must be 1 to 10." }
        if !(100_000...100_000_000).contains(tokensPerCycle) { return "Tokens a cycle must be 100K to 100M." }
        if !(300...86_400).contains(stepSeconds) { return "Time a step must be 5 minutes to 24 hours." }
        return nil
    }
}

/// Where a loop's step threads run. Metric readings and the cycle stay on the owning host.
public enum LoopPlacement: Codable, Hashable, Sendable {
    case thisMac
    case mac(hostID: UUID)
    /// The Fleet as one unit: each step goes to the Mac with the most room.
    case auto

    private enum CodingKeys: String, CodingKey { case type, hostID }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "mac": self = .mac(hostID: try c.decode(UUID.self, forKey: .hostID))
        case "auto": self = .auto
        default: self = .thisMac
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .thisMac: try c.encode("thisMac", forKey: .type)
        case .mac(let hostID):
            try c.encode("mac", forKey: .type)
            try c.encode(hostID, forKey: .hostID)
        case .auto: try c.encode("auto", forKey: .type)
        }
    }
}

// MARK: - Cycles

/// A cycle's steps. A Run loop's one step is `run`.
public enum LoopStep: String, CaseIterable, Hashable, Sendable, LenientRawEnum {
    case suggest, solutions, pick, build, reflect, run
    public static let fallback = LoopStep.run
}

/// Marks a step thread (`AutomationOrigin.loopStep`): which cycle and step it works on.
public struct LoopStepRef: Codable, Hashable, Sendable {
    public var cycleID: UUID
    public var step: LoopStep
    /// The suggestion a Solutions step solves.
    public var suggestionID: String?

    public init(cycleID: UUID, step: LoopStep, suggestionID: String? = nil) {
        self.cycleID = cycleID
        self.step = step
        self.suggestionID = suggestionID
    }
}

/// One pass of a Goal loop (`loops/<id>/cycles.json`). Times are seconds since 1970.
public struct LoopCycle: Codable, Hashable, Sendable, Identifiable {
    public enum Phase: String, Hashable, Sendable, LenientRawEnum {
        case suggesting, solving, picking, building, reviewing, reflecting
        case done, nothingToDo, stopped, failed, interrupted
        public static let fallback = Phase.interrupted

        /// The cycle is over.
        public var isEnded: Bool {
            switch self {
            case .done, .nothingToDo, .stopped, .failed, .interrupted: true
            default: false
            }
        }
    }

    public enum PRState: String, Hashable, Sendable, LenientRawEnum {
        case open, merged, closed
        public static let fallback = PRState.open
    }

    public var id: UUID
    /// Numbered per loop ("Cycle 7").
    public var number: Int
    /// Bumped on every change; each control names the revision it acts on.
    public var revision: UInt64
    /// What started it ("Scheduled run", "#12 Fix login · issue opened", "Metric slipped").
    public var trigger: String?
    public var startedAt: Double
    public var endedAt: Double?
    public var phase: Phase
    public var steps: [LoopStepRecord]
    public var suggestions: [LoopSuggestion]
    public var options: [LoopOption]
    public var pick: LoopPick?
    public var pullRequestURL: String?
    public var prState: PRState?
    /// When the pull request merged or closed: Reflect starts after the metric's next reading, or a day later.
    public var prChangedAt: Double?
    public var reflection: LoopReflection?
    /// Tokens its steps used, against `LoopBudget.tokensPerCycle`.
    public var tokens: Int

    public init(id: UUID = UUID(), number: Int, revision: UInt64 = 1, trigger: String? = nil, startedAt: Double,
                endedAt: Double? = nil, phase: Phase = .suggesting, steps: [LoopStepRecord] = [],
                suggestions: [LoopSuggestion] = [], options: [LoopOption] = [], pick: LoopPick? = nil,
                pullRequestURL: String? = nil, prState: PRState? = nil, prChangedAt: Double? = nil, reflection: LoopReflection? = nil,
                tokens: Int = 0) {
        self.id = id
        self.number = number
        self.revision = revision
        self.trigger = trigger
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.phase = phase
        self.steps = steps
        self.suggestions = suggestions
        self.options = options
        self.pick = pick
        self.pullRequestURL = pullRequestURL
        self.prState = prState
        self.prChangedAt = prChangedAt
        self.reflection = reflection
        self.tokens = tokens
    }

    private enum CodingKeys: String, CodingKey {
        case id, number, revision, trigger, startedAt, endedAt, phase, steps, suggestions, options, pick
        case pullRequestURL, prState, prChangedAt, reflection, tokens
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        number = try c.decode(Int.self, forKey: .number)
        revision = try c.decodeIfPresent(UInt64.self, forKey: .revision) ?? 1
        trigger = try c.decodeIfPresent(String.self, forKey: .trigger)
        startedAt = try c.decode(Double.self, forKey: .startedAt)
        endedAt = try c.decodeIfPresent(Double.self, forKey: .endedAt)
        phase = try c.decodeIfPresent(Phase.self, forKey: .phase) ?? .interrupted
        steps = try c.decodeIfPresent([LoopStepRecord].self, forKey: .steps) ?? []
        suggestions = try c.decodeIfPresent([LoopSuggestion].self, forKey: .suggestions) ?? []
        options = try c.decodeIfPresent([LoopOption].self, forKey: .options) ?? []
        pick = try c.decodeIfPresent(LoopPick.self, forKey: .pick)
        pullRequestURL = try c.decodeIfPresent(String.self, forKey: .pullRequestURL)
        prState = try c.decodeIfPresent(PRState.self, forKey: .prState)
        prChangedAt = try c.decodeIfPresent(Double.self, forKey: .prChangedAt)
        reflection = try c.decodeIfPresent(LoopReflection.self, forKey: .reflection)
        tokens = try c.decodeIfPresent(Int.self, forKey: .tokens) ?? 0
    }
}

/// Evidence for one local attempt, independent of how the run or step ended.
/// Absent on older records and when the host has no startup evidence.
public struct AutomationStartup: Codable, Hashable, Sendable {
    public enum Phase: String, Hashable, Sendable, LenientRawEnum {
        case pending, needsInput, ready, active, handled, admissionFailed, failed, cancelled, unknown
        public static let fallback = Phase.unknown
    }

    /// Not a retry authorization. Only a rejection before dispatch proves notSent.
    public enum Delivery: String, Hashable, Sendable, LenientRawEnum {
        case notSent, uncertain, confirmed
        public static let fallback = Delivery.uncertain
    }

    public enum Recovery: String, Hashable, Sendable, LenientRawEnum {
        case enableHarness, installHarness, signIn, editModel, editThinking, locateFolder, unknown
        public static let fallback = Recovery.unknown
    }

    public let phase: Phase
    public let delivery: Delivery
    public let recovery: Recovery?
    public let engine: AgentEngine?

    public init(phase: Phase, delivery: Delivery = .uncertain, recovery: Recovery? = nil, engine: AgentEngine? = nil) {
        self.phase = phase
        self.delivery = delivery
        self.recovery = recovery
        self.engine = engine
    }
}

/// One step's thread in a cycle.
public struct LoopStepRecord: Codable, Hashable, Sendable {
    public enum State: String, Hashable, Sendable, LenientRawEnum {
        case running, needsYou, done, failed, stopped, interrupted
        public static let fallback = State.interrupted
    }

    public var step: LoopStep
    public var agentID: AgentID?
    public var suggestionID: String?
    public var state: State
    public var startedAt: Double
    public var endedAt: Double?
    public var tokens: Int
    /// Why a failed step failed ("budget", "no report").
    public var failure: String?
    /// The Mac its thread runs on when that isn't the loop's own (placed across the Fleet): "Solutions on Mac mini".
    public var host: String?
    /// Since when its thread has waited on a person's answer; that wait doesn't count against its time budget.
    public var askedAt: Double?
    public var startup: AutomationStartup?

    public init(step: LoopStep, agentID: AgentID? = nil, suggestionID: String? = nil, state: State = .running,
                startedAt: Double, endedAt: Double? = nil, tokens: Int = 0, failure: String? = nil, host: String? = nil,
                askedAt: Double? = nil, startup: AutomationStartup? = nil) {
        self.startup = startup
        self.askedAt = askedAt
        self.host = host
        self.step = step
        self.agentID = agentID
        self.suggestionID = suggestionID
        self.state = state
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.tokens = tokens
        self.failure = failure
    }

    private enum CodingKeys: String, CodingKey { case step, agentID, suggestionID, state, startedAt, endedAt, tokens, failure, host, askedAt, startup }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        step = try c.decode(LoopStep.self, forKey: .step)
        agentID = try c.decodeIfPresent(AgentID.self, forKey: .agentID)
        suggestionID = try c.decodeIfPresent(String.self, forKey: .suggestionID)
        state = try c.decodeIfPresent(State.self, forKey: .state) ?? .interrupted
        startedAt = try c.decode(Double.self, forKey: .startedAt)
        endedAt = try c.decodeIfPresent(Double.self, forKey: .endedAt)
        tokens = try c.decodeIfPresent(Int.self, forKey: .tokens) ?? 0
        failure = try c.decodeIfPresent(String.self, forKey: .failure)
        host = try c.decodeIfPresent(String.self, forKey: .host)
        askedAt = try c.decodeIfPresent(Double.self, forKey: .askedAt)
        startup = try c.decodeIfPresent(AutomationStartup.self, forKey: .startup)
    }
}

/// What a step thread on another Mac reported (`fleet.dispatch.loop.v1`): the Mac that ran it checked it against the step's tool,
/// and the loop's own Mac applies it to the cycle as if its own thread had sent it. Only the step's own report is set.
public struct LoopStepReport: Codable, Hashable, Sendable {
    /// `loop_suggest` (Suggest).
    public var suggestions: [LoopSuggestion]?
    /// `loop_options` (Solutions).
    public var options: [LoopOption]?
    /// `loop_reflect` (Reflect), and the reading its `loop_metric` gave.
    public var reflection: LoopReflection?
    public var metric: Double?
    /// `loop_note`: lines for the loop's journal.
    public var notes: [String]

    public init(suggestions: [LoopSuggestion]? = nil, options: [LoopOption]? = nil, reflection: LoopReflection? = nil,
                metric: Double? = nil, notes: [String] = []) {
        self.suggestions = suggestions
        self.options = options
        self.reflection = reflection
        self.metric = metric
        self.notes = notes
    }

    private enum CodingKeys: String, CodingKey { case suggestions, options, reflection, metric, notes }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        suggestions = try c.decodeIfPresent([LoopSuggestion].self, forKey: .suggestions)
        options = try c.decodeIfPresent([LoopOption].self, forKey: .options)
        reflection = try c.decodeIfPresent(LoopReflection.self, forKey: .reflection)
        metric = try c.decodeIfPresent(Double.self, forKey: .metric)
        notes = try c.decodeIfPresent([String].self, forKey: .notes) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(suggestions, forKey: .suggestions)
        try c.encodeIfPresent(options, forKey: .options)
        try c.encodeIfPresent(reflection, forKey: .reflection)
        try c.encodeIfPresent(metric, forKey: .metric)
        if !notes.isEmpty { try c.encode(notes, forKey: .notes) }
    }
}

/// A loop step sent to another Mac (`FleetDispatchRecord.loopStep`): which loop, cycle and step it works on. The receiving Mac starts the
/// step thread with it (`SHEPHERD_LOOP_STEP`), so the thread gets its step's tool and nothing that starts other loops.
public struct FleetLoopStep: Codable, Hashable, Sendable {
    /// The loop on the sending Mac.
    public var automationID: AutomationID
    public var cycleID: UUID
    public var step: LoopStep
    public var suggestionID: String?
    /// The step's thread id on the loop's Mac, reserved for this try of the step: the cycle knows the step by it, and the dispatch's
    /// id is made from it (a retried step is a new dispatch, the same try sent again is not).
    public var agentID: AgentID

    public init(automationID: AutomationID, cycleID: UUID, step: LoopStep, suggestionID: String? = nil, agentID: AgentID) {
        self.automationID = automationID
        self.cycleID = cycleID
        self.step = step
        self.suggestionID = suggestionID
        self.agentID = agentID
    }

    public var ref: LoopStepRef { LoopStepRef(cycleID: cycleID, step: step, suggestionID: suggestionID) }
}

/// An opportunity Suggest found (`loop_suggest`).
public struct LoopSuggestion: Codable, Hashable, Sendable, Identifiable {
    public enum Confidence: String, Hashable, Sendable, LenientRawEnum {
        case low, medium, high
        public static let fallback = Confidence.medium
    }

    public enum State: String, Hashable, Sendable, LenientRawEnum {
        case open, exploring, solved, dismissed
        public static let fallback = State.open
    }

    public var id: String
    public var title: String
    /// Links or quotes.
    public var evidence: [String]
    /// The expected effect, in words ("p95 −80 ms").
    public var impact: String
    public var confidence: Confidence
    public var state: State
    public var dismissReason: String?

    public init(id: String, title: String, evidence: [String] = [], impact: String = "", confidence: Confidence = .medium,
                state: State = .open, dismissReason: String? = nil) {
        self.id = id
        self.title = title
        self.evidence = evidence
        self.impact = impact
        self.confidence = confidence
        self.state = state
        self.dismissReason = dismissReason
    }

    private enum CodingKeys: String, CodingKey { case id, title, evidence, impact, confidence, state, dismissReason }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        evidence = try c.decodeIfPresent([String].self, forKey: .evidence) ?? []
        impact = try c.decodeIfPresent(String.self, forKey: .impact) ?? ""
        confidence = try c.decodeIfPresent(Confidence.self, forKey: .confidence) ?? .medium
        state = try c.decodeIfPresent(State.self, forKey: .state) ?? .open
        dismissReason = try c.decodeIfPresent(String.self, forKey: .dismissReason)
    }
}

/// One way to act on a suggestion (`loop_options`).
public struct LoopOption: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var suggestionID: String
    /// "A", "B", "C".
    public var letter: String
    public var title: String
    public var summary: String
    public var pros: [String]
    public var cons: [String]
    /// Files and size, in words.
    public var scope: String
    public var risk: String
    /// What it should do to the metric.
    public var expect: String
    /// The mockup design, for an option that changes UI.
    public var designRef: String?
    public var recommended: Bool

    public init(id: String, suggestionID: String, letter: String, title: String, summary: String = "", pros: [String] = [],
                cons: [String] = [], scope: String = "", risk: String = "", expect: String = "", designRef: String? = nil,
                recommended: Bool = false) {
        self.id = id
        self.suggestionID = suggestionID
        self.letter = letter
        self.title = title
        self.summary = summary
        self.pros = pros
        self.cons = cons
        self.scope = scope
        self.risk = risk
        self.expect = expect
        self.designRef = designRef
        self.recommended = recommended
    }

    private enum CodingKeys: String, CodingKey {
        case id, suggestionID, letter, title, summary, pros, cons, scope, risk, expect, designRef, recommended
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        suggestionID = try c.decodeIfPresent(String.self, forKey: .suggestionID) ?? ""
        letter = try c.decodeIfPresent(String.self, forKey: .letter) ?? ""
        title = try c.decode(String.self, forKey: .title)
        summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        pros = try c.decodeIfPresent([String].self, forKey: .pros) ?? []
        cons = try c.decodeIfPresent([String].self, forKey: .cons) ?? []
        scope = try c.decodeIfPresent(String.self, forKey: .scope) ?? ""
        risk = try c.decodeIfPresent(String.self, forKey: .risk) ?? ""
        expect = try c.decodeIfPresent(String.self, forKey: .expect) ?? ""
        designRef = try c.decodeIfPresent(String.self, forKey: .designRef)
        recommended = try c.decodeIfPresent(Bool.self, forKey: .recommended) ?? false
    }
}

/// The choice made at Pick: an option, or a person's own words.
public struct LoopPick: Codable, Hashable, Sendable {
    public enum By: String, Hashable, Sendable, LenientRawEnum {
        case person
        /// The recommended option, built without asking (`LoopPickMode.recommended`).
        case auto
        public static let fallback = By.person
    }

    public var optionID: String?
    public var text: String?
    public var by: By
    public var at: Double

    public init(optionID: String? = nil, text: String? = nil, by: By = .person, at: Double) {
        self.optionID = optionID
        self.text = text
        self.by = by
        self.at = at
    }
}

/// What Reflect concluded (`loop_reflect`).
public struct LoopReflection: Codable, Hashable, Sendable {
    public enum Outcome: String, Hashable, Sendable, LenientRawEnum {
        case helped, noChange, hurt, rejected
        public static let fallback = Outcome.noChange
    }

    public var outcome: Outcome
    /// One paragraph, kept in the journal.
    public var lesson: String
    public var goalMet: Bool
    /// The metric before the change and after it.
    public var before: Double?
    public var after: Double?

    public init(outcome: Outcome, lesson: String, goalMet: Bool = false, before: Double? = nil, after: Double? = nil) {
        self.outcome = outcome
        self.lesson = lesson
        self.goalMet = goalMet
        self.before = before
        self.after = after
    }
}

// MARK: - Journal, readings and digests

/// One line of a loop's append-only journal (`loops/<id>/journal.jsonl`).
public struct LoopJournalEntry: Codable, Hashable, Sendable, Identifiable {
    public enum Kind: String, CaseIterable, Hashable, Sendable, LenientRawEnum {
        case cycleStarted, suggestion, dismissal, pick, prOpened, prMerged, prClosed, reading
        case lesson, goalMet, goalSlipped, note, signal
        public static let fallback = Kind.note
    }

    public var id: UUID
    public var at: Double
    public var kind: Kind
    /// The cycle's number, when the entry belongs to one.
    public var cycle: Int?
    public var text: String
    public var detail: String?
    /// Always in the digest step threads get.
    public var pinned: Bool

    public init(id: UUID = UUID(), at: Double, kind: Kind, cycle: Int? = nil, text: String, detail: String? = nil, pinned: Bool = false) {
        self.id = id
        self.at = at
        self.kind = kind
        self.cycle = cycle
        self.text = text
        self.detail = detail
        self.pinned = pinned
    }

    private enum CodingKeys: String, CodingKey { case id, at, kind, cycle, text, detail, pinned }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        at = try c.decode(Double.self, forKey: .at)
        kind = try c.decode(Kind.self, forKey: .kind)
        cycle = try c.decodeIfPresent(Int.self, forKey: .cycle)
        text = try c.decode(String.self, forKey: .text)
        detail = try c.decodeIfPresent(String.self, forKey: .detail)
        pinned = try c.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
    }
}

/// A page of the journal, newest first.
public struct LoopJournalPage: Codable, Hashable, Sendable {
    public var entries: [LoopJournalEntry]
    /// Older entries exist: ask again from the last entry (`before` its time, `beforeID` its id).
    public var hasMore: Bool
    /// Why part of the journal couldn't be read (bad lines are skipped, never rewritten).
    public var problem: String?

    public init(entries: [LoopJournalEntry], hasMore: Bool = false, problem: String? = nil) {
        self.entries = entries
        self.hasMore = hasMore
        self.problem = problem
    }
}

/// One metric reading: a number, or the reason there is none (a gap).
public struct LoopReading: Codable, Hashable, Sendable {
    public var at: Double
    public var value: Double?
    public var failure: String?

    public init(at: Double, value: Double? = nil, failure: String? = nil) {
        self.at = at
        self.value = value
        self.failure = failure
    }
}

public enum LoopGoalState: String, Hashable, Sendable, LenientRawEnum {
    case working, met, slipped
    public static let fallback = LoopGoalState.working
}

/// The day's summary across a host's loops, built with no model (`loops/digests.json`).
public struct LoopDigest: Codable, Hashable, Sendable {
    public struct Item: Codable, Hashable, Sendable {
        public var automationID: AutomationID
        public var name: String
        public var metric: Double?
        /// The change since yesterday's reading.
        public var change: Double?
        public var unit: String?
        public var cycles: Int
        public var prsOpened: Int
        public var prsMerged: Int
        public var picksWaiting: Int
        public var lessons: [String]
        public var goalState: LoopGoalState?

        public init(automationID: AutomationID, name: String, metric: Double? = nil, change: Double? = nil, unit: String? = nil,
                    cycles: Int = 0, prsOpened: Int = 0, prsMerged: Int = 0, picksWaiting: Int = 0, lessons: [String] = [],
                    goalState: LoopGoalState? = nil) {
            self.automationID = automationID
            self.name = name
            self.metric = metric
            self.change = change
            self.unit = unit
            self.cycles = cycles
            self.prsOpened = prsOpened
            self.prsMerged = prsMerged
            self.picksWaiting = picksWaiting
            self.lessons = lessons
            self.goalState = goalState
        }

        private enum CodingKeys: String, CodingKey {
            case automationID, name, metric, change, unit, cycles, prsOpened, prsMerged, picksWaiting, lessons, goalState
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            automationID = try c.decode(AutomationID.self, forKey: .automationID)
            name = try c.decode(String.self, forKey: .name)
            metric = try c.decodeIfPresent(Double.self, forKey: .metric)
            change = try c.decodeIfPresent(Double.self, forKey: .change)
            unit = try c.decodeIfPresent(String.self, forKey: .unit)
            cycles = try c.decodeIfPresent(Int.self, forKey: .cycles) ?? 0
            prsOpened = try c.decodeIfPresent(Int.self, forKey: .prsOpened) ?? 0
            prsMerged = try c.decodeIfPresent(Int.self, forKey: .prsMerged) ?? 0
            picksWaiting = try c.decodeIfPresent(Int.self, forKey: .picksWaiting) ?? 0
            lessons = try c.decodeIfPresent([String].self, forKey: .lessons) ?? []
            goalState = try c.decodeIfPresent(LoopGoalState.self, forKey: .goalState)
        }
    }

    /// The host's local day, "2026-12-07".
    public var day: String
    public var builtAt: Double
    public var items: [Item]

    public init(day: String, builtAt: Double, items: [Item] = []) {
        self.day = day
        self.builtAt = builtAt
        self.items = items
    }
}

// MARK: - Built-in loops

/// A starting point in the New loop sheet: it fills the definition, and the person reviews it
/// and saves. Each starts with the Pick checkpoint on.
public struct LoopTemplate: Hashable, Sendable, Identifiable {
    /// A field the person fills before saving.
    public enum Ask: String, Hashable, Sendable {
        case metricCommand, metricTarget
    }

    public var id: String
    public var name: String
    public var prompt: String
    public var trigger: AutomationTrigger
    public var loop: LoopSpec
    public var asks: [Ask]

    public init(id: String, name: String, prompt: String, trigger: AutomationTrigger, loop: LoopSpec, asks: [Ask] = []) {
        self.id = id
        self.name = name
        self.prompt = prompt
        self.trigger = trigger
        self.loop = loop
        self.asks = asks
    }

    /// The automation this template makes for `cwd`, before the person reviews it.
    public func automation(cwd: String, id: AutomationID = AutomationID()) -> Automation {
        var automation = Automation(id: id, name: name, prompt: prompt, cwd: cwd, trigger: trigger)
        automation.loop = loop
        return automation
    }

    private static let weekly = AutomationTrigger.schedule(AutomationSchedule(rrule: "FREQ=WEEKLY;BYDAY=MO;BYHOUR=9;BYMINUTE=0"))
    private static let daily = AutomationTrigger.schedule(AutomationSchedule(rrule: "FREQ=DAILY;BYHOUR=9;BYMINUTE=0"))

    public static let builtIns: [LoopTemplate] = [
        LoopTemplate(
            id: "security", name: "Security",
            prompt: "Keep this repository free of high and critical security advisories. Prefer the smallest upgrade or fix that closes an alert.",
            trigger: weekly,
            loop: LoopSpec(
                goal: "No open high or critical advisories.",
                metric: LoopMetricSpec(
                    source: .command("gh api 'repos/{owner}/{repo}/dependabot/alerts?state=open&severity=high,critical&per_page=100' --jq length"),
                    unit: "alerts", better: .lower, target: 0),
                signals: [.github(LoopGitHubSignals(issues: false, pullRequests: false, ciFailures: false, alerts: true))])),
        LoopTemplate(
            id: "ciHealth", name: "CI health",
            prompt: "Keep the default branch green. Find the cause of failing and flaky runs and fix it, not the symptom.",
            trigger: daily,
            loop: LoopSpec(
                goal: "The default branch stays green, with flaky tests under 2%.",
                metric: LoopMetricSpec(
                    source: .ci(workflow: "ci.yml", measure: .passRate, runs: 20), unit: "%", better: .higher, target: 98),
                signals: [.github(LoopGitHubSignals(issues: false, pullRequests: false, ciFailures: true, alerts: false))])),
        LoopTemplate(
            id: "performance", name: "Performance",
            prompt: "Bring the measured number under its target. Show before and after measurements for every change.",
            trigger: weekly,
            loop: LoopSpec(
                goal: "The measured command stays under its target.",
                metric: LoopMetricSpec(source: .command(""), unit: "ms", better: .lower, target: 0),
                signals: [.github(LoopGitHubSignals(issues: false, pullRequests: true, ciFailures: false, alerts: false))]),
            asks: [.metricCommand, .metricTarget]),
        LoopTemplate(
            id: "bugBacklog", name: "Bug backlog",
            prompt: "Work the bug backlog down, newest and most reacted first. One bug per change.",
            trigger: daily,
            loop: LoopSpec(
                goal: "Open bugs labeled bug stay below the target.",
                metric: LoopMetricSpec(source: .githubCount(query: "is:issue is:open label:bug"), unit: "bugs", better: .lower, target: 10),
                signals: [.github(LoopGitHubSignals(issues: true, pullRequests: false, ciFailures: false, alerts: false, filter: "label:bug"))])),
    ]
}
