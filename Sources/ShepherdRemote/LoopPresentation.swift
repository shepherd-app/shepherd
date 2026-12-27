import Foundation
import ShepherdCore
import ShepherdProtocol

// Goal loops as a client words them: a cycle's five steps ("Done,
// 4m", "Waits on you", "After the PR merges"), a metric's value and trend ("412 ms", "−56 ms in 30
// days · 112 to go"), the Loops list's Now and Last columns, and the editor's form. Pure values,
// shared by the Mac and the iPhone and iPad (beside `AutomationsModel`).

/// One of a cycle's five steps as the strip draws it.
public struct LoopStepCell: Equatable, Sendable, Identifiable {
    public enum State: Equatable, Sendable {
        /// Finished (or picked).
        case done
        /// The cycle is on this step: working, or waiting on you.
        case current
        /// Not reached yet, or never needed.
        case later
        /// Failed, stopped or interrupted: Retry step.
        case failed
    }

    /// What the link under the step does.
    public enum Action: Equatable, Sendable {
        case openThread(AgentID)
        case pick
        case retry
    }

    public var step: LoopStep
    /// "Suggest".
    public var title: String
    /// "Done, 4m", "Waits on you", "After your pick".
    public var word: String
    public var state: State
    /// Waits on you (the board's orange).
    public var attention: Bool
    public var action: Action?
    public var startupIssue: AutomationStartupIssue?
    public var uncertainDelivery = false
    public var retryAfterConfirmation = false

    public var id: LoopStep { step }

    public init(step: LoopStep, title: String, word: String, state: State, attention: Bool = false, action: Action? = nil) {
        self.step = step
        self.title = title
        self.word = word
        self.state = state
        self.attention = attention
        self.action = action
    }

    /// The link's words: "Open thread", "Pick an option", "Retry step".
    public var actionTitle: String? {
        switch action {
        case .openThread?: uncertainDelivery ? "Open original thread" : "Open thread"
        case .pick?: "Pick an option"
        case .retry?: "Retry step"
        case nil: nil
        }
    }
}

/// How a phrase in a loop's row reads: quiet, ordinary, waiting on you, or failed.
public enum LoopTone: Equatable, Sendable {
    case quiet, normal, attention, failed
}

public enum LoopWords {
    /// The steps a cycle's strip shows, in order (a Run loop's one step is `run`, never drawn here).
    public static let strip: [LoopStep] = [.suggest, .solutions, .pick, .build, .reflect]

    public static func title(_ step: LoopStep) -> String {
        switch step {
        case .suggest: "Suggest"
        case .solutions: "Solutions"
        case .pick: "Pick"
        case .build: "Build"
        case .reflect: "Reflect"
        case .run: "Run"
        }
    }

    /// The step a live cycle is on; nil once it ended.
    public static func current(_ phase: LoopCycle.Phase) -> LoopStep? {
        switch phase {
        case .suggesting: .suggest
        case .solving: .solutions
        case .picking: .pick
        case .building, .reviewing: .build
        case .reflecting: .reflect
        case .done, .nothingToDo, .stopped, .failed, .interrupted: nil
        }
    }

    // MARK: Steps

    private static func startupStatus(_ record: LoopStepRecord) -> String? {
        switch (record.state, record.startup?.phase) {
        case (.running, .pending): "Starting"
        case (.running, .ready): "Ready"
        case (.needsYou, .needsInput), (.running, .needsInput): "Needs input"
        case (.failed, .admissionFailed), (.failed, .failed): "Can't start"
        default: nil
        }
    }

    /// The cycle's five steps as its strip shows them. `now` times a running step.
    public static func steps(_ cycle: LoopCycle, now: Date = Date()) -> [LoopStepCell] {
        let current = current(cycle.phase)
        let reached = Set(cycle.steps.map(\.step)).union(cycle.pick == nil ? [] : [.pick])
        return strip.map { step in
            let title = title(step)
            if step == .pick { return pickCell(cycle, current: current == .pick) }
            // Solutions may run once per explored suggestion: the latest says how it stands.
            guard let record = cycle.steps.last(where: { $0.step == step }) else {
                let word = cycle.phase.isEnded && !reached.contains(step) ? "Not needed" : waitingWord(step, cycle: cycle)
                return LoopStepCell(step: step, title: title, word: word, state: .later)
            }
            let open = record.agentID.map(LoopStepCell.Action.openThread)
            if record.startup?.delivery == .uncertain, [.failed, .stopped, .interrupted].contains(record.state) {
                let issue = AutomationStartupIssue(record.startup, reason: record.failure, original: record.agentID)
                let warning = AutomationStartupIssue.warning(original: record.agentID)
                let word = issue.map { "Can't start: \($0.message)" }
                    ?? [record.failure, warning].compactMap { $0 }.joined(separator: " ")
                var cell = LoopStepCell(step: step, title: title, word: word, state: .failed, action: open)
                cell.startupIssue = issue
                cell.uncertainDelivery = true
                cell.retryAfterConfirmation = record.state == .interrupted ? cycle.phase == .interrupted
                    : !cycle.phase.isEnded && !(step == .solutions && cycle.pick != nil)
                return cell
            }
            switch record.state {
            case .running:
                let elapsed = duration(now.timeIntervalSince1970 - record.startedAt)
                if step == .build, cycle.phase == .reviewing, let pr = pullRequestNumber(cycle.pullRequestURL) {
                    return LoopStepCell(step: step, title: title, word: "PR #\(pr) open", state: .current, action: open)
                }
                if let status = startupStatus(record) {
                    return LoopStepCell(step: step, title: title, word: status, state: .current, action: open)
                }
                // A step another Mac of the Fleet runs says where: "Working on Mac mini, 4m".
                return LoopStepCell(step: step, title: title, word: record.host.map { "Working on \($0), \(elapsed)" } ?? "Working, \(elapsed)",
                                    state: .current, action: open)
            case .needsYou:
                return LoopStepCell(step: step, title: title, word: startupStatus(record) ?? "Asks you", state: .current, attention: true, action: open)
            case .done:
                let took = record.endedAt.map { duration($0 - record.startedAt) }
                if step == .build, let pr = pullRequestNumber(cycle.pullRequestURL) {
                    let state = cycle.prState.map { $0 == .merged ? "merged" : $0 == .closed ? "closed" : "open" } ?? "open"
                    return LoopStepCell(step: step, title: title, word: "PR #\(pr) \(state)",
                                        state: current == .build ? .current : .done, action: open)
                }
                return LoopStepCell(step: step, title: title, word: took.map { "Done, \($0)" } ?? "Done", state: .done, action: open)
            case .failed:
                let issue = AutomationStartupIssue(record.startup, reason: record.failure)
                let word = issue.map { "Can't start: \($0.message)" } ?? record.failure.map { "Failed: \($0)" } ?? "Failed"
                var cell = LoopStepCell(step: step, title: title, word: word, state: .failed, action: cycle.phase.isEnded ? open : .retry)
                cell.startupIssue = issue
                return cell
            case .stopped:
                // Its thread may be gone. Past the pick, another Solutions would only take the cycle back.
                let over = cycle.phase.isEnded || (step == .solutions && cycle.pick != nil)
                return LoopStepCell(step: step, title: title, word: "Stopped", state: .failed, action: over ? open : .retry)
            case .interrupted:
                return LoopStepCell(step: step, title: title, word: "Interrupted", state: .failed,
                                    action: cycle.phase == .interrupted ? .retry : open)
            }
        }
    }

    private static func pickCell(_ cycle: LoopCycle, current: Bool) -> LoopStepCell {
        let title = title(.pick)
        if current { return LoopStepCell(step: .pick, title: title, word: "Waits on you", state: .current, attention: true, action: .pick) }
        guard let pick = cycle.pick else {
            let word = cycle.phase.isEnded ? "Not needed" : "After the options"
            return LoopStepCell(step: .pick, title: title, word: word, state: .later)
        }
        let letter = pick.optionID.flatMap { id in cycle.options.first { $0.id == id }?.letter }
        let what = letter.map { "\($0)" } ?? "your own words"
        let word = pick.by == .auto ? "Built \(what), recommended" : "You picked \(what)"
        return LoopStepCell(step: .pick, title: title, word: word, state: .done)
    }

    private static func waitingWord(_ step: LoopStep, cycle: LoopCycle) -> String {
        switch step {
        case .suggest: "Starting"
        case .solutions: "After suggestions"
        case .pick: "After the options"
        case .build: "After your pick"
        case .reflect: "After the PR merges"
        case .run: "Starting"
        }
    }

    // MARK: Values

    /// "412", "0.97", "1.5": whole numbers without a point, the rest to two places at most.
    public static func number(_ value: Double) -> String {
        if !value.isFinite { return "—" }
        let rounded = (value * 100).rounded() / 100
        if rounded == rounded.rounded() { return String(Int(rounded)) }
        var text = String(format: "%.2f", rounded)
        while text.hasSuffix("0") { text.removeLast() }
        return text
    }

    /// "412 ms", "97%", "34 bugs"; "—" with no value.
    public static func metric(_ value: Double?, unit: String) -> String {
        guard let value else { return "—" }
        return number(value) + unitSuffix(unit)
    }

    /// The unit after a number: "%" closes up, the rest after a space.
    public static func unitSuffix(_ unit: String) -> String {
        let unit = unit.trimmingCharacters(in: .whitespaces)
        if unit.isEmpty { return "" }
        return unit == "%" ? unit : " " + unit
    }

    /// A signed change with a true minus: "−56 ms", "+3%".
    public static func change(_ value: Double, unit: String) -> String {
        (value < 0 ? "\u{2212}" : "+") + number(abs(value)) + unitSuffix(unit)
    }

    /// "48s", "4m", "2h", "3d", as the boards write a step's length and how long ago.
    public static func duration(_ seconds: Double) -> String {
        let whole = Int(max(0, seconds))
        if whole < 60 { return "\(whole)s" }
        if whole < 3600 { return "\(whole / 60)m" }
        if whole < 86_400 { return "\(whole / 3600)h" }
        return "\(whole / 86_400)d"
    }

    /// "hourly", "every 5 min", "every 6 hours", "daily".
    public static func interval(_ seconds: Int) -> String {
        switch seconds {
        case 3600: return "hourly"
        case 86_400: return "daily"
        case let s where s % 3600 == 0: return "every \(s / 3600) hours"
        default: return "every \(max(1, seconds / 60)) min"
        }
    }

    /// The metric's source, in words: the command as written, "ci.yml pass rate over 20 runs".
    public static func source(_ source: LoopMetricSpec.Source) -> String {
        switch source {
        case .command(let command): command
        case .ci(let workflow, let measure, let runs): "\(workflow) \(measure == .passRate ? "pass rate" : "median duration") over \(runs) runs"
        case .githubCount(let query): query
        case .agent(let description): description
        case .mcp(let call, _): "\(call.server) \(call.tool)"
        }
    }

    /// Under the goal: "scripts/bench-checkout.sh --p95 · read hourly · lower is better".
    public static func metricLine(_ metric: LoopMetricSpec) -> String {
        [source(metric.source), "read " + interval(metric.intervalSeconds),
         metric.better == .lower ? "lower is better" : "higher is better"].joined(separator: " · ")
    }

    /// "target 300 · lower is better".
    public static func target(_ metric: LoopMetricSpec) -> String {
        "target \(number(metric.target)) · \(metric.better == .lower ? "lower" : "higher") is better"
    }

    /// The values a chart draws: the readings that have one, oldest first.
    public static func values(_ readings: [LoopReading]) -> [(at: Double, value: Double)] {
        readings.compactMap { reading in reading.value.map { (reading.at, $0) } }.sorted { $0.at < $1.at }
    }

    /// Beside the big number: "−56 ms in 30 days · 112 to go", or "Goal met" once it meets the target.
    public static func trend(_ readings: [LoopReading], metric: LoopMetricSpec, now: Date = Date()) -> String? {
        let values = values(readings)
        guard let last = values.last else { return nil }
        var parts: [String] = []
        if let first = values.first, values.count > 1 {
            let days = max(1, Int(((now.timeIntervalSince1970 - first.at) / 86_400).rounded()))
            parts.append(change(last.value - first.value, unit: metric.unit) + " in \(days) day\(days == 1 ? "" : "s")")
        }
        parts.append(metric.meets(last.value) ? "Goal met" : number(abs(last.value - metric.target)) + " to go")
        return parts.joined(separator: " · ")
    }

    /// Each merged pull request and where the chart marks it: where it merged (older cycles: where
    /// Reflect started, else where the cycle ended).
    public static func mergedPullRequests(_ cycles: [LoopCycle]) -> [(at: Double, number: Int)] {
        cycles.compactMap { cycle in
            guard cycle.prState == .merged, let number = pullRequestNumber(cycle.pullRequestURL) else { return nil }
            let at = cycle.prChangedAt ?? cycle.steps.first { $0.step == .reflect }?.startedAt ?? cycle.endedAt
            return at.map { ($0, number) }
        }
    }

    /// The pull request's number from its page.
    public static func pullRequestNumber(_ url: String?) -> Int? {
        url.flatMap { URL(string: $0) }.flatMap { Int($0.lastPathComponent) }
    }

    // MARK: The Loops list

    /// The Trigger column: "Weekdays at 09:00, or a slip", "On a slip", "By hand".
    public static func trigger(_ automation: Automation) -> String {
        let base = AutomationTriggerText.summary(automation.trigger)
        guard let loop = automation.loop else { return base ?? "By hand" }
        var words = base ?? ""
        if loop.onSlip { words = words.isEmpty ? "On a slip" : words + ", or a slip" }
        if loop.continues { words = words.isEmpty ? "Continues" : words + ", continues" }
        return words.isEmpty ? "Run now" : words
    }

    /// How the loop's goal stands from what a client can read: its latest reflection, else its
    /// latest reading against the target.
    public static func goalState(_ loop: LoopSpec, cycles: [LoopCycle], readings: [LoopReading]) -> LoopGoalState? {
        if let reflection = cycles.last(where: { $0.reflection != nil })?.reflection, reflection.goalMet,
           loop.metric == nil {
            return .met
        }
        guard let metric = loop.metric, let last = values(readings).last else { return nil }
        if metric.meets(last.value) { return .met }
        let slip = metric.target * (1 + (metric.better == .lower ? 1 : -1) * metric.slipPercent / 100)
        let slipped = metric.better == .lower ? last.value > slip : last.value < slip
        return slipped ? .slipped : .working
    }

    /// The Last column for a Goal loop: what its newest cycle waits on, else how its goal stands,
    /// else how the cycle ended. "Pick waits on you, 2h", "Building, cycle 4", "Goal met, watching",
    /// "PR #311 merged, 3h ago".
    public static func last(_ loop: LoopSpec, cycle: LoopCycle?, goal: LoopGoalState?, now: Date = Date()) -> (String, LoopTone) {
        guard let cycle else {
            if goal == .met { return (loop.afterDone == .keepWatching ? "Goal met, watching" : "Goal met", .normal) }
            return ("No cycles yet", .quiet)
        }
        if let step = current(cycle.phase), let attempt = cycle.steps.last(where: { $0.step == step }),
           let word = startupStatus(attempt) {
            return ("\(word), cycle \(cycle.number)", attempt.state == .failed ? .failed : attempt.state == .needsYou ? .attention : .normal)
        }
        let since = { (at: Double) in duration(now.timeIntervalSince1970 - at) }
        switch cycle.phase {
        case .picking:
            let ready = cycle.steps.last(where: { $0.step == .solutions })?.endedAt ?? cycle.startedAt
            return ("Pick waits on you, \(since(ready))", .attention)
        case .suggesting: return ("Suggesting, cycle \(cycle.number)", .normal)
        case .solving: return ("Solving, cycle \(cycle.number)", .normal)
        case .building: return ("Building, cycle \(cycle.number)", .normal)
        case .reviewing:
            let pr = pullRequestNumber(cycle.pullRequestURL).map { "PR #\($0) waits for review" } ?? "Waits for review"
            return (pr, .normal)
        case .reflecting: return ("Reflecting, cycle \(cycle.number)", .normal)
        case .done, .nothingToDo, .stopped, .failed, .interrupted: break
        }
        if cycle.steps.contains(where: { $0.state == .needsYou }) { return ("Asks you, cycle \(cycle.number)", .attention) }
        if goal == .met { return (loop.afterDone == .keepWatching ? "Goal met, watching" : "Goal met", .normal) }
        let ago = (cycle.endedAt ?? cycle.startedAt)
        switch cycle.phase {
        case .failed: return ("Cycle \(cycle.number) failed, \(since(ago)) ago", .failed)
        case .interrupted: return ("Cycle \(cycle.number) interrupted", .failed)
        case .stopped: return ("Stopped, \(since(ago)) ago", .quiet)
        case .nothingToDo: return ("Nothing to do, \(since(ago)) ago", .quiet)
        default:
            if let pr = pullRequestNumber(cycle.pullRequestURL), let state = cycle.prState, state != .open {
                return ("PR #\(pr) \(state == .merged ? "merged" : "closed"), \(since(ago)) ago", .normal)
            }
            return ("Done, \(since(ago)) ago", .normal)
        }
    }

    /// A Goal loop's word in the sidebar while a cycle goes: "pick", "building"; nil once it ended.
    public static func sidebarWord(_ cycle: LoopCycle?) -> String? {
        switch cycle?.phase {
        case .suggesting?: "suggesting"
        case .solving?: "solving"
        case .picking?: "pick"
        case .building?: "building"
        case .reviewing?: "in review"
        case .reflecting?: "reflecting"
        default: nil
        }
    }

    /// "Goal loop · cycle 7 · Auto across the Fleet".
    public static func summary(_ loop: LoopSpec, cycle: LoopCycle?) -> String {
        ["Goal loop", cycle.map { "cycle \($0.number)" }, placement(loop.placement, hostName: nil)].compactMap { $0 }.joined(separator: " · ")
    }

    /// "This Mac", "Auto across the Fleet", the Mac's name.
    public static func placement(_ placement: LoopPlacement, hostName: String?) -> String {
        switch placement {
        case .thisMac: "This Mac"
        case .mac: hostName ?? "Another Mac"
        case .auto: "Auto across the Fleet"
        }
    }

    /// "Cycle 7, started 09:00 on schedule" for the card; "Started today 09:00 on schedule" beside the cycle's title.
    public static func started(_ cycle: LoopCycle, now: Date = Date(), calendar: Calendar = .current) -> String {
        let date = Date(timeIntervalSince1970: cycle.startedAt)
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        let clock = String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
        let day = calendar.isDate(date, inSameDayAs: now) ? "today " : calendar.isDateInYesterday(date) ? "yesterday " : ""
        let why = cycle.trigger.map { " · " + $0 } ?? ""
        return "Started \(day)\(clock)\(why)"
    }

    /// The day column of a journal row: "Today", "Yesterday", "Sep 27"; with the time on today's.
    public static func journalDay(_ at: Double, now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current) -> (day: String, time: String?) {
        let date = Date(timeIntervalSince1970: at)
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        let clock = String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
        if calendar.isDate(date, inSameDayAs: now) { return ("Today", clock) }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return ("Yesterday", nil)
        }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.setLocalizedDateFormatFromTemplate("MMM d")
        return (formatter.string(from: date), nil)
    }

    /// The journal's kinds a filter shows: Lessons, Picks, Readings.
    public static func kinds(_ filter: LoopJournalFilter) -> Set<LoopJournalEntry.Kind>? {
        switch filter {
        case .all: nil
        case .lessons: [.lesson]
        case .picks: [.pick, .dismissal]
        case .readings: [.reading, .goalMet, .goalSlipped]
        }
    }

    /// A lesson's small line in the Lessons column: "Cycle 6 · helped, −38 ms", "Pinned by you".
    public static func lessonCaption(_ entry: LoopJournalEntry) -> String {
        if entry.kind == .note || entry.pinned && entry.cycle == nil { return "Pinned by you" }
        return [entry.cycle.map { "Cycle \($0)" }, entry.detail].compactMap { $0 }.joined(separator: " · ")
    }

    /// Guardrails beside the cycle: "1 of 6", "0 of 2", "1.3M of 4M tokens".
    public static func tokens(_ count: Int) -> String {
        if count >= 1_000_000 { return number(Double(count) / 1_000_000) + "M" }
        if count >= 1000 { return number((Double(count) / 1000).rounded()) + "K" }
        return "\(count)"
    }
}

/// The journal's filter (All, Lessons, Picks, Readings).
public enum LoopJournalFilter: String, CaseIterable, Hashable, Sendable {
    case all, lessons, picks, readings

    public var title: String {
        switch self {
        case .all: "All"
        case .lessons: "Lessons"
        case .picks: "Picks"
        case .readings: "Readings"
        }
    }
}

// MARK: - The editor

/// One summary row of the loop editor (LoopEditorPhone): "Target" over "Lower is better · read
/// hourly", "300 ms" at the trailing edge. The iPhone and iPad push each row's page; the Mac sheet
/// opens the ones it doesn't show inline.
public struct LoopEditorRow: Equatable, Sendable {
    public var title: String
    public var detail: String?
    public var value: String?

    public init(_ title: String, detail: String? = nil, value: String? = nil) {
        self.title = title
        self.detail = detail
        self.value = value
    }
}

/// The MCP metric's call as fields: the server and tool, its arguments as JSON, and the dot path
/// to the number in its result.
public struct LoopMCPCallForm: Equatable, Sendable {
    public var server = ""
    public var tool = ""
    public var arguments = "{}"
    /// Empty: the last number the tool answers.
    public var path = ""

    public init() {}

    public init(_ call: LoopMCPCall, path: String?) {
        server = call.server
        tool = call.tool
        arguments = call.arguments
        self.path = path ?? ""
    }

    public var call: LoopMCPCall {
        LoopMCPCall(server: server.trimmingCharacters(in: .whitespacesAndNewlines), tool: tool.trimmingCharacters(in: .whitespacesAndNewlines),
                    arguments: arguments)
    }

    public var trimmedPath: String? {
        let path = path.trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : path
    }
}

/// An MCP source as its page edits it: the call, where the items are, what names each one, and how
/// often the host polls. `source()` says what's wrong in the host's words.
public struct LoopMCPSourceForm: Equatable, Sendable {
    /// The polling intervals the page offers (the host takes a minute at the least).
    public static let intervals = [60, 120, 300, 600, 900, 1800, 3600]

    public var call = LoopMCPCallForm()
    /// Empty: the result itself when it's a list, else its first list.
    public var items = ""
    public var id = "id"
    public var intervalSeconds = LoopMCPSource.defaultInterval

    public init() {}

    public init(_ source: LoopMCPSource) {
        call = LoopMCPCallForm(source.call, path: nil)
        items = source.items ?? ""
        id = source.id
        intervalSeconds = source.intervalSeconds
    }

    public func source() throws(LoopFormError) -> LoopMCPSource {
        let items = items.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = LoopMCPSource(call: call.call, items: items.isEmpty ? nil : items, id: id.trimmingCharacters(in: .whitespacesAndNewlines),
                                   intervalSeconds: intervalSeconds)
        if let problem = source.validationError { throw LoopFormError(problem) }
        return source
    }

    public var error: String? {
        do { _ = try source(); return nil } catch { return error.message }
    }

    /// The hint under the arguments: what `{{since}}` becomes.
    public static let argumentsHint = "A JSON object. \(LoopMCPCall.sincePlaceholder) becomes when the last poll began, so each poll asks only for what's new."
}

/// The Goal sections of the loop editor as plain fields (the Mac sheet and the iOS form). Text
/// fields stay text until `spec` reads them, so a half-typed target never moves. Every setting of a
/// `LoopSpec` has a field here: what the form can't show it still saves as it was.
public struct LoopSpecForm: Equatable, Sendable {
    public enum Kind: String, CaseIterable, Hashable, Sendable { case run, goal }
    public enum MetricKind: String, CaseIterable, Hashable, Sendable {
        /// `mcp` reads a tool on one of the loop's MCP servers (`mcpMetric`).
        case none, command, ci, githubCount, agent, mcp

        public var title: String {
            switch self {
            case .none: "No metric"
            case .command: "Command"
            case .ci: "CI"
            case .githubCount: "GitHub count"
            case .agent: "Agent"
            case .mcp: "MCP tool"
            }
        }
    }
    public enum DoneKind: String, CaseIterable, Hashable, Sendable {
        case metric, agent, command

        public var title: String {
            switch self {
            case .metric: "The metric meets its target"
            case .agent: "Reflect judges it met"
            case .command: "A command exits 0"
            }
        }

        /// The summary row's word: "Meets target".
        public var short: String {
            switch self {
            case .metric: "Meets target"
            case .agent: "Reflect judges"
            case .command: "Command exits 0"
            }
        }
    }

    public var kind: Kind = .run
    public var goal = ""
    public var metricKind: MetricKind = .none
    /// The command, workflow, search or description, by `metricKind` (an MCP metric is `mcpMetric`).
    public var metricText = ""
    public var mcpMetric = LoopMCPCallForm()
    public var ciMeasure: LoopMetricSpec.CIMeasure = .passRate
    public var ciRuns = 20
    public var better: LoopMetricSpec.Direction = .lower
    public var target = ""
    public var unit = ""
    public var intervalSeconds = LoopMetricSpec.defaultInterval
    public var slipPercent: Double = 5
    public var done: DoneKind = .agent
    public var doneCommand = ""
    public var afterDone: LoopAfterDone = .stop
    public var signals: [LoopSignalSource] = [.github(.all)]
    /// The servers step threads may see, and the only ones the host calls for the metric and sources.
    public var mcpServers: [String] = []
    public var onSlip = false
    public var continues = false
    public var pick: LoopPickMode = .ask
    public var explore: LoopExplore = .top
    public var budget: LoopBudget = .default
    public var placement: LoopPlacement = .thisMac
    /// Starts a cycle when a signal or new MCP items arrive (`LoopSpec.onSignal`).
    public var onSignal = false
    /// A model and thinking level per step; a step without one takes the loop's.
    public var stepModels = LoopStepModels()
    public var writes = LoopWritePolicy()
    /// Step notes, which no editor shows: kept as they were.
    var notes = LoopStepNotes()

    /// The intervals the editor offers.
    public static let intervals = [300, 900, 1800, 3600, 6 * 3600, 86_400]
    /// The steps that take their own model.
    public static let modelSteps: [LoopStep] = [.suggest, .solutions, .build, .reflect]
    /// The steps the write policy lists; only those after Pick can be switched on.
    public static let writeSteps: [LoopStep] = [.suggest, .solutions, .build, .reflect]

    public init() {}

    public init(_ spec: LoopSpec?) {
        guard let spec else { return }
        kind = .goal
        goal = spec.goal
        if let metric = spec.metric {
            switch metric.source {
            case .command(let command): (metricKind, metricText) = (.command, command)
            case .ci(let workflow, let measure, let runs): (metricKind, metricText, ciMeasure, ciRuns) = (.ci, workflow, measure, runs)
            case .githubCount(let query): (metricKind, metricText) = (.githubCount, query)
            case .agent(let description): (metricKind, metricText) = (.agent, description)
            case .mcp(let call, let path): (metricKind, mcpMetric) = (.mcp, LoopMCPCallForm(call, path: path))
            }
            better = metric.better
            target = LoopWords.number(metric.target)
            unit = metric.unit
            intervalSeconds = metric.intervalSeconds
            slipPercent = metric.slipPercent
        }
        switch spec.doneCheck {
        case .metric: done = .metric
        case .agent: done = .agent
        case .command(let command): (done, doneCommand) = (.command, command)
        }
        afterDone = spec.afterDone
        signals = spec.signals
        mcpServers = spec.mcpServers
        onSlip = spec.onSlip
        continues = spec.continues
        pick = spec.pick
        explore = spec.explore
        budget = spec.budget
        placement = spec.placement
        notes = spec.steps
        onSignal = spec.onSignal
        stepModels = spec.stepModels
        writes = spec.writes
    }

    /// A built-in's definition, for the person to review.
    public mutating func apply(_ template: LoopTemplate) {
        let saved = (budget, placement)
        self = LoopSpecForm(template.loop)
        (budget, placement) = saved
        // A template's zero target and empty command are the fields it asks for.
        if template.asks.contains(.metricTarget) { target = "" }
    }

    /// Switching on a metric brings its defaults: the metric done check, keep watching and the slip trigger.
    public mutating func setMetricKind(_ next: MetricKind) {
        let had = metricKind != .none
        metricKind = next
        if next == .none {
            if done == .metric { done = .agent }
            afterDone = .stop
            onSlip = false
        } else if !had {
            done = .metric
            afterDone = .keepWatching
            onSlip = true
        }
    }

    public func metricSpec() throws(LoopFormError) -> LoopMetricSpec? {
        do {
            let text = metricText.trimmingCharacters(in: .whitespacesAndNewlines)
            let source: LoopMetricSpec.Source
            switch metricKind {
            case .none: return nil
            case .command: source = .command(text)
            case .ci: source = .ci(workflow: text, measure: ciMeasure, runs: ciRuns)
            case .githubCount: source = .githubCount(query: text)
            case .agent: source = .agent(description: text)
            case .mcp: source = .mcp(mcpMetric.call, path: mcpMetric.trimmedPath)
            }
            let typed = target.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
            guard let value = Double(typed), value.isFinite else { throw LoopFormError("The target must be a number in \(unit.isEmpty ? "the metric's unit" : unit).") }
            return LoopMetricSpec(source: source, unit: unit.trimmingCharacters(in: .whitespaces), better: better, target: value,
                                  intervalSeconds: intervalSeconds, slipPercent: slipPercent)
        }
    }

    /// The definition to save: nil for a Run loop. Throws what's wrong, in the host's words.
    public func spec() throws(LoopFormError) -> LoopSpec? {
        guard kind == .goal else { return nil }
        let metric = try metricSpec()
        let doneCheck: LoopDoneCheck = switch done {
        case .metric: .metric
        case .agent: .agent
        case .command: .command(doneCommand.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let spec = LoopSpec(goal: goal.trimmingCharacters(in: .whitespacesAndNewlines), metric: metric, signals: signals, steps: notes,
                            doneCheck: doneCheck, afterDone: afterDone, pick: pick, explore: explore, budget: budget,
                            placement: placement, mcpServers: mcpServers, onSlip: metric != nil && onSlip, continues: continues,
                            onSignal: onSignal, stepModels: stepModels, writes: writes)
        if let problem = spec.validationError { throw LoopFormError(problem) }
        return spec
    }

    /// The editor's error line, nil when it can save.
    public var error: String? {
        do { _ = try spec(); return nil } catch { return error.message }
    }

    /// The slip trigger's row: "When a reading misses the target by more than 5%".
    public var slipWords: String {
        "When a reading misses the target by more than \(LoopWords.number(slipPercent))%"
    }

    /// The signal chips: "GitHub issues labeled perf", "Command: npm audit", "MCP: team-chat search_messages".
    public var signalWords: [String] {
        signals.map(Self.words)
    }

    static func words(_ signal: LoopSignalSource) -> String {
        switch signal {
        case .github(let github):
            var kinds: [String] = []
            if github.issues { kinds.append("issues") }
            if github.pullRequests { kinds.append("PRs") }
            if github.ciFailures { kinds.append("CI failures") }
            if github.alerts { kinds.append("alerts") }
            let what = kinds.count == 4 ? "activity" : kinds.joined(separator: ", ")
            return "GitHub \(what.isEmpty ? "nothing" : what)" + (github.filter.map { " matching \($0)" } ?? "")
        case .command(let command): return "Command: \(command)"
        case .mcp(let source): return "MCP: \(source.call.server) \(source.call.tool)"
        case .unknown: return "Unknown"
        }
    }

    // MARK: MCP servers and sources

    /// The loop names `server` already (pi treats `-` and `_` in a name alike).
    public func names(_ server: String) -> Bool {
        let key = LoopMCPCall.normalized(server)
        return !key.isEmpty && mcpServers.contains { LoopMCPCall.normalized($0) == key }
    }

    /// Adds `server` to the servers steps may use: the host calls only servers the loop names.
    public mutating func useServer(_ server: String) {
        let name = server.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty, !names(name) { mcpServers.append(name) }
    }

    /// The MCP metric reads `server`, which the loop then names.
    public mutating func setMetricServer(_ server: String) {
        mcpMetric.server = server
        useServer(server)
    }

    /// The loop's MCP sources and where each is in `signals`.
    public var mcpSources: [(index: Int, source: LoopMCPSource)] {
        signals.enumerated().compactMap { index, signal in
            if case .mcp(let source) = signal { (index, source) } else { nil }
        }
    }

    /// Saves a source's page: replaces the signal at `index`, else adds it; its server joins the loop's.
    public mutating func saveSource(_ draft: LoopMCPSourceForm, at index: Int?) throws(LoopFormError) {
        let source = try draft.source()
        if let index, signals.indices.contains(index) { signals[index] = .mcp(source) } else { signals.append(.mcp(source)) }
        useServer(source.call.server)
    }

    public mutating func removeSignal(at index: Int) {
        if signals.indices.contains(index) { signals.remove(at: index) }
    }

    /// The loop's GitHub signal, the first when it has more than one.
    public var githubSignals: LoopGitHubSignals? {
        for signal in signals { if case .github(let github) = signal { return github } }
        return nil
    }

    /// Changes the GitHub signal, adding one with every kind off when there is none.
    public mutating func updateGitHub(_ change: (inout LoopGitHubSignals) -> Void) {
        if let index = signals.firstIndex(where: { if case .github = $0 { true } else { false } }), case .github(var github) = signals[index] {
            change(&github)
            signals[index] = .github(github)
        } else {
            var github = LoopGitHubSignals(issues: false, pullRequests: false, ciFailures: false, alerts: false)
            change(&github)
            signals.append(.github(github))
        }
    }

    // MARK: Steps

    public func stepModel(_ step: LoopStep) -> LoopStepModel? { stepModels[step] }

    /// A step's model and thinking; both nil take the loop's own.
    public mutating func setStepModel(_ step: LoopStep, model: String?, thinking: ThinkingLevel?) {
        let model = model.flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
        let value = model == nil && thinking == nil ? nil : LoopStepModel(model: model, thinking: thinking)
        switch step {
        case .suggest: stepModels.suggest = value
        case .solutions: stepModels.solutions = value
        case .build: stepModels.build = value
        case .reflect: stepModels.reflect = value
        case .pick, .run: break
        }
    }

    /// Only the steps after Pick may be given writes here; one before it (set elsewhere) can be taken away.
    public static func canAllowWrites(_ step: LoopStep) -> Bool { step == .build || step == .reflect }

    public func writes(in step: LoopStep) -> Bool { writes.steps.contains(step) }

    public mutating func setWrites(_ on: Bool, in step: LoopStep) {
        if on {
            guard Self.canAllowWrites(step), !writes.steps.contains(step) else { return }
            writes.steps = Self.writeSteps.filter { writes.steps.contains($0) || $0 == step }
        } else {
            writes.steps.removeAll { $0 == step }
        }
    }

    /// Adds a write-tool pattern ("chat/post_*"); says why one can't be.
    public mutating func addWriteTool(_ pattern: String) throws(LoopFormError) {
        let pattern = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        if let problem = LoopWritePolicy(tools: [pattern]).validationError { throw LoopFormError(problem) }
        if !writes.tools.contains(pattern) { writes.tools.append(pattern) }
    }

    // MARK: Summary rows

    public var metricRow: LoopEditorRow {
        switch metricKind {
        case .none: LoopEditorRow("Metric", detail: "Reflect judges the goal in words", value: MetricKind.none.title)
        case .mcp:
            LoopEditorRow("Metric", detail: mcpMetric.server.isEmpty ? nil : ([mcpMetric.server, mcpMetric.tool].joined(separator: " ")
                + (mcpMetric.trimmedPath.map { " · \($0)" } ?? "")), value: metricKind.title)
        default: LoopEditorRow("Metric", detail: metricText.isEmpty ? nil : metricText, value: metricKind.title)
        }
    }

    public var targetRow: LoopEditorRow {
        LoopEditorRow("Target", detail: (better == .lower ? "Lower is better" : "Higher is better") + " · read " + LoopWords.interval(intervalSeconds),
                      value: target.isEmpty ? nil : target + LoopWords.unitSuffix(unit))
    }

    public var doneRow: LoopEditorRow {
        LoopEditorRow("Done when", detail: afterDone == .keepWatching ? "Then keep watching" : "Then stop", value: done.short)
    }

    /// "Weekdays at 09:00, and on a slip", with how many triggers start a cycle.
    public func triggersRow(_ trigger: AutomationTrigger) -> LoopEditorRow {
        var parts: [String] = []
        if let words = AutomationTriggerText.summary(trigger) { parts.append(words) }
        if onSlip, metricKind != .none { parts.append("on a slip") }
        if onSignal { parts.append("on a signal") }
        let count = parts.count + (continues ? 1 : 0)
        if continues { parts.append("continues") }
        let detail = parts.isEmpty ? "Only when you run it" : parts.count == 1 ? parts[0]
            : parts.dropLast().joined(separator: ", ") + ", and " + parts.last!
        return LoopEditorRow("Triggers", detail: detail, value: count == 0 ? nil : "\(count)")
    }

    public var pickRow: LoopEditorRow {
        LoopEditorRow("Pick", detail: explore == .top ? "Explore the top suggestion" : "Explore every suggestion",
                      value: pick == .ask ? "Ask me" : "Recommended")
    }

    /// "2 at once · 6 a day · 2 open PRs"; `maxConcurrent` is the automation's own.
    public func limitsRow(maxConcurrent: Int) -> LoopEditorRow {
        let concurrent = maxConcurrent == 0 ? "No limit at once" : "\(maxConcurrent) at once"
        let daily = budget.cyclesPerDay == 0 ? "no daily cap" : "\(budget.cyclesPerDay) a day"
        return LoopEditorRow("Limits", detail: [concurrent, daily, "\(budget.openPRs) open PRs"].joined(separator: " · "))
    }

    public var signalsRow: LoopEditorRow {
        LoopEditorRow("Signals", detail: signals.isEmpty ? "Only the inbox" : signalWords.joined(separator: ", "),
                      value: signals.isEmpty ? nil : "\(signals.count)")
    }

    public var serversRow: LoopEditorRow {
        LoopEditorRow("MCP servers", detail: mcpServers.isEmpty ? "Steps use no MCP servers" : mcpServers.joined(separator: ", "),
                      value: mcpServers.isEmpty ? "None" : "\(mcpServers.count)")
    }

    /// "Suggest: claude-haiku-4-5 · low"; "Each step uses the loop's model" when none has its own.
    public var stepModelsRow: LoopEditorRow { stepModelsRow(names: .none) }

    /// `stepModelsRow`, each model named as its harness names it (`ModelNames`).
    public func stepModelsRow(names: ModelNameLookup) -> LoopEditorRow {
        let own = Self.modelSteps.compactMap { step in stepModels[step].map { (step, $0) } }
        guard !own.isEmpty else { return LoopEditorRow("Step models", detail: "Each step uses the loop's model") }
        let detail = own.map { step, model in LoopWords.title(step) + ": " + Self.modelWords(model, names: names) }.joined(separator: ", ")
        return LoopEditorRow("Step models", detail: detail, value: "\(own.count)")
    }

    /// "claude-haiku-4-5 · low", "The loop's model · high".
    public static func modelWords(_ model: LoopStepModel, names: ModelNameLookup = .none) -> String {
        let name = model.model.map { names.name(of: $0) ?? $0.split(separator: "/").last.map(String.init) ?? $0 } ?? "The loop's model"
        return name + (model.thinking.map { " · " + $0.title.lowercased() } ?? "")
    }

    /// "In Build and Reflect · any tool not marked read-only".
    public var writesRow: LoopEditorRow {
        let steps = Self.writeSteps.filter(writes.steps.contains).map(LoopWords.title)
        let whereWords = steps.isEmpty ? "Never" : "In " + (steps.count == 1 ? steps[0] : steps.dropLast().joined(separator: ", ") + " and " + steps.last!)
        let what = writes.tools.isEmpty ? "any tool not marked read-only" : writes.tools.joined(separator: ", ")
        return LoopEditorRow("Writes", detail: whereWords + " · " + what)
    }
}

public struct LoopFormError: Error, Equatable, Sendable {
    public var message: String
    public init(_ message: String) { self.message = message }
}

extension LoopWords {
    /// A source on the loop's page: "team-chat search_messages" beside "Polled 4m ago · next in 1m ·
    /// 128 seen", or why its polls fail.
    public static func sourceStatus(_ status: LoopSourceStatus, now: Date = Date()) -> (label: String, value: String, failing: Bool) {
        let seconds = now.timeIntervalSince1970
        var parts: [String] = [status.lastPolledAt.map { "Polled \(duration(seconds - $0)) ago" } ?? "Not polled yet"]
        if let next = status.nextPollAt { parts.append(next > seconds ? "next in \(duration(next - seconds))" : "next now") }
        parts.append("\(status.seen) seen")
        if status.failures > 0 {
            parts.append(status.failures == 1 ? "1 failed poll" : "\(status.failures) failed polls in a row")
            if let problem = status.problem { parts.append(problem) }
        }
        return ("\(status.server) \(status.tool)", parts.joined(separator: " · "), status.failures > 0)
    }
}
