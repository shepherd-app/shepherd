import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI
import ShepherdSidebar

// What a Goal loop's page draws (LoopCycle, LoopJournal), derived once per change from the loop
// as its host saved it and its cycles, readings and journal as the host last sent them.

struct LoopPageModel: Equatable {
    struct Suggestion: Equatable, Identifiable {
        enum Action: Equatable { case pick, explore }
        var id: String
        var number: Int
        var title: String
        var detail: String
        var evidence: String?
        var status: String
        var tone: LoopPhraseTone
        var note: String?
        var dimmed: Bool
        var action: Action?
        var canDismiss: Bool
    }

    /// An ended cycle beside the current one: "Cycle 6 · PR #311 merged: precompute shipping zones".
    struct CycleSummary: Equatable, Identifiable {
        var id: Int
        var title: String
        var detail: String?
    }

    struct Fact: Equatable, Identifiable {
        var label: String
        var value: String
        /// Drawn as a failure (an MCP source whose polls fail).
        var failing = false
        var id: String { label }
    }

    struct Entry: Equatable, Identifiable {
        var id: UUID
        var at: Double
        var kind: LoopJournalEntry.Kind
        var day: String
        var time: String?
        var title: String
        var detail: String?
        var pinned: Bool
    }

    struct Lesson: Equatable, Identifiable {
        var id: UUID
        var caption: String
        var text: String
    }

    var key: AutomationKey
    var name: String
    var runCount: Int
    var canEdit: Bool
    var canRun: Bool
    /// The trigger is paused (Resume), else watching (Pause); nil where it can't be told.
    var paused: Bool?

    var goal: String
    /// "scripts/bench-checkout.sh --p95 · read hourly · lower is better".
    var metricLine: String?
    var value: String?
    var unit: String?
    /// "−56 ms in 30 days · 112 to go".
    var trend: String?
    /// "p95 checkout latency" over the journal's chart: the goal's metric, in words.
    var metricTitle: String?
    var points: [LoopChartPoint] = []
    var targetValue: Double?
    var targetLabel: String?
    var marks: [LoopChartMark] = []

    /// The newest cycle, its controls fenced by its revision.
    var cycle: LoopCycle?
    /// "Started today 09:00 · on schedule · This Mac".
    var cycleStarted: String?
    var steps: [LoopStepCell] = []
    var canStop = false
    var suggestions: [Suggestion] = []

    var pinned: [Lesson] = []
    var recentCycles: [CycleSummary] = []
    var guardrails: [Fact] = []
    /// Each MCP source: when it last polled and polls next, what it has seen, why it fails.
    var sources: [Fact] = []

    var entries: [Entry] = []
    /// Older entries wait on the host: Show older entries reads the next page.
    var entriesHaveMore = false
    var lessons: [Lesson] = []
    var record: [Fact] = []
    var problem: String?

    /// The journal tab's chart range.
    enum Range: String, CaseIterable, Hashable {
        case week, sixtyDays, all

        var title: String {
            switch self {
            case .week: "7 days"
            case .sixtyDays: "60 days"
            case .all: "All"
            }
        }

        var seconds: Double? {
            switch self {
            case .week: 7 * 86_400
            case .sixtyDays: 60 * 86_400
            case .all: nil
            }
        }
    }

    func points(_ range: Range, now: Date) -> [LoopChartPoint] {
        guard let seconds = range.seconds else { return points }
        return points.filter { $0.x >= now.timeIntervalSince1970 - seconds }
    }

    func entries(_ filter: LoopJournalFilter) -> [Entry] {
        guard let kinds = LoopWords.kinds(filter) else { return entries }
        return entries.filter { kinds.contains($0.kind) }
    }

    /// The chart's dates under the journal's chart: its first, middle and last day.
    static func axis(_ points: [LoopChartPoint], calendar: Calendar = .current, locale: Locale = .current) -> [String] {
        guard let first = points.first?.x, let last = points.last?.x, last > first else { return [] }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.setLocalizedDateFormatFromTemplate("MMM d")
        return [first, (first + last) / 2, last].map { formatter.string(from: Date(timeIntervalSince1970: $0)) }
    }

    // MARK: Making it

    static func make(key: AutomationKey, automation: Automation, record: LoopRecord?, runCount: Int, canEdit: Bool, canRun: Bool,
                     paused: Bool?, hostName: String?, sources: [LoopSourceStatus] = [], now: Date = Date(),
                     calendar: Calendar = .current) -> LoopPageModel? {
        guard let spec = automation.loop else { return nil }
        let cycles = record?.cycles ?? []
        let values = LoopWords.values(record?.readings ?? [])
        var model = LoopPageModel(key: key, name: automation.name, runCount: runCount, canEdit: canEdit, canRun: canRun, paused: paused,
                                  goal: spec.goal)
        model.problem = record?.problem
        if let metric = spec.metric {
            model.metricLine = LoopWords.metricLine(metric)
            model.value = values.last.map { LoopWords.number($0.value) }
            model.unit = metric.unit
            model.trend = LoopWords.trend(record?.readings ?? [], metric: metric, now: now)
            model.metricTitle = spec.goal
            model.points = values.map { LoopChartPoint(x: $0.at, y: $0.value) }
            model.targetValue = metric.target
            model.targetLabel = "target " + LoopWords.metric(metric.target, unit: metric.unit)
            model.marks = AutomationsPageModel.marks(cycles)
        }
        if let cycle = cycles.last {
            model.cycle = cycle
            model.cycleStarted = LoopWords.started(cycle, now: now, calendar: calendar) + " · "
                + LoopWords.placement(spec.placement, hostName: hostName)
            model.steps = LoopWords.steps(cycle, now: now)
            model.canStop = !cycle.phase.isEnded && canEdit
            model.suggestions = suggestions(cycle, canEdit: canEdit)
        }
        let journal = record?.journal ?? []
        model.pinned = journal.filter { $0.pinned && $0.kind == .note }.map { Lesson(id: $0.id, caption: "Pinned by you", text: $0.text) }
        model.recentCycles = cycles.dropLast().reversed().prefix(4).map { summary($0, unit: spec.metric?.unit ?? "") }
        model.guardrails = guardrails(spec, cycles: cycles, automation: automation, hostName: hostName, now: now, calendar: calendar)
        model.sources = sources.map { status in
            let words = LoopWords.sourceStatus(status, now: now)
            return Fact(label: words.label, value: words.value, failing: words.failing)
        }
        model.entries = journal.map { entry in
            let (day, time) = LoopWords.journalDay(entry.at, now: now, calendar: calendar)
            let title: String = switch entry.kind {
            case .lesson: "Lesson" + (entry.cycle.map { " · cycle \($0)" } ?? "")
            default: (entry.cycle.map { "Cycle \($0) · " } ?? "") + entry.text
            }
            let detail = entry.kind == .lesson ? entry.text : entry.detail
            return Entry(id: entry.id, at: entry.at, kind: entry.kind, day: day, time: time, title: title, detail: detail, pinned: entry.pinned)
        }
        model.entriesHaveMore = record?.journalHasMore ?? false
        model.lessons = journal.filter { $0.pinned || $0.kind == .lesson }
            .sorted { ($0.pinned ? 0 : 1, -$0.at) < ($1.pinned ? 0 : 1, -$1.at) }
            .map { Lesson(id: $0.id, caption: LoopWords.lessonCaption($0), text: $0.text) }
        model.record = loopRecord(cycles, unit: spec.metric?.unit ?? "")
        return model
    }

    static func suggestions(_ cycle: LoopCycle, canEdit: Bool) -> [Suggestion] {
        cycle.suggestions.enumerated().map { index, suggestion in
            let options = cycle.options.count { $0.suggestionID == suggestion.id }
            var row = Suggestion(id: suggestion.id, number: index + 1, title: suggestion.title, detail: suggestion.impact,
                                 evidence: suggestion.evidence.isEmpty ? nil : suggestion.evidence.joined(separator: "   "),
                                 status: "", tone: .normal, note: nil, dimmed: false, action: nil,
                                 canDismiss: canEdit && suggestion.state == .open && !cycle.phase.isEnded)
            switch suggestion.state {
            case .dismissed:
                (row.status, row.tone, row.dimmed) = ("Dismissed", .quiet, true)
                row.note = suggestion.dismissReason.map { "\u{201C}\($0)\u{201D}" }
            case .exploring:
                (row.status, row.tone, row.note) = ("Solving", .normal, "A Solutions thread works on it")
            case .solved where options > 0:
                (row.status, row.tone) = ("\(options) option\(options == 1 ? "" : "s")", cycle.phase == .picking ? .attention : .normal)
                if cycle.phase == .picking {
                    row.note = "Pick one"
                    row.action = canEdit ? .pick : nil
                }
            case .solved, .open:
                (row.status, row.tone, row.note) = ("Explore", .action, "Not solved yet")
                row.action = canEdit && !cycle.phase.isEnded ? .explore : nil
                if row.action == nil { row.tone = .quiet }
            }
            return row
        }
    }

    /// An ended cycle in a line: what it built and what Reflect learned.
    static func summary(_ cycle: LoopCycle, unit: String) -> CycleSummary {
        let option = cycle.pick?.optionID.flatMap { id in cycle.options.first { $0.id == id } }
        let what = option.map { ": " + $0.title.prefix(1).lowercased() + $0.title.dropFirst() } ?? ""
        let pr = LoopWords.pullRequestNumber(cycle.pullRequestURL)
        let title: String
        switch (cycle.phase, cycle.prState) {
        case (_, .merged?): title = "PR \(pr.map { "#\($0)" } ?? "") merged\(what)"
        case (_, .closed?): title = "Rejected\(what)"
        case (.nothingToDo, _): title = "Nothing to do"
        case (.failed, _): title = "Failed"
        case (.stopped, _): title = "Stopped"
        case (.interrupted, _): title = "Interrupted"
        default: title = option.map { "Built \($0.title)" } ?? "Done"
        }
        var detail: String?
        if let reflection = cycle.reflection {
            let change = reflection.before.flatMap { before in reflection.after.map { LoopWords.change($0 - before, unit: unit) } }
            detail = "Reflect: " + [change, reflection.lesson].compactMap { $0 }.joined(separator: ". ")
        } else if cycle.phase == .nothingToDo {
            detail = cycle.trigger.map { "Started \($0)" }
        } else if let reason = cycle.suggestions.first(where: { $0.dismissReason != nil })?.dismissReason {
            detail = "You: \u{201C}\(reason)\u{201D}"
        }
        return CycleSummary(id: cycle.number, title: title, detail: detail)
    }

    static func guardrails(_ spec: LoopSpec, cycles: [LoopCycle], automation: Automation, hostName: String?, now: Date,
                           calendar: Calendar) -> [Fact] {
        let today = cycles.count { calendar.isDate(Date(timeIntervalSince1970: $0.startedAt), inSameDayAs: now) }
        let open = cycles.count { $0.prState == .open }
        let budget = spec.budget
        var facts = [Fact(label: "Cycles today", value: budget.cyclesPerDay == 0 ? "\(today), no daily cap" : "\(today) of \(budget.cyclesPerDay)"),
                     Fact(label: "Open loop PRs", value: "\(open) of \(budget.openPRs)")]
        if let cycle = cycles.last {
            facts.append(Fact(label: "This cycle", value: "\(LoopWords.tokens(cycle.tokens)) of \(LoopWords.tokens(budget.tokensPerCycle)) tokens"))
        }
        facts.append(Fact(label: "Runs on", value: LoopWords.placement(spec.placement, hostName: hostName)))
        return facts
    }

    /// The journal tab's record: cycles and how many reached a PR, merged ones and what they moved,
    /// rejections, and tokens spent.
    static func loopRecord(_ cycles: [LoopCycle], unit: String) -> [Fact] {
        let withPR = cycles.count { $0.pullRequestURL != nil }
        let merged = cycles.filter { $0.prState == .merged }
        let moved = merged.compactMap { cycle in cycle.reflection.flatMap { r in r.before.flatMap { b in r.after.map { $0 - b } } } }
        let dismissed = cycles.reduce(0) { $0 + $1.suggestions.count { $0.state == .dismissed } }
        let closed = cycles.count { $0.prState == .closed }
        let tokens = cycles.reduce(0) { $0 + $1.tokens }
        var mergedWords = merged.count == 1 ? "1 PR" : "\(merged.count) PRs"
        if !moved.isEmpty { mergedWords += ", " + LoopWords.change(moved.reduce(0, +), unit: unit) }
        return [Fact(label: "Cycles", value: "\(cycles.count), \(withPR) with a PR"),
                Fact(label: "Merged", value: mergedWords),
                Fact(label: "Rejected", value: "\(dismissed) suggestion\(dismissed == 1 ? "" : "s"), \(closed) PR\(closed == 1 ? "" : "s")"),
                Fact(label: "Spent", value: "\(LoopWords.tokens(tokens)) tokens")]
    }
}
