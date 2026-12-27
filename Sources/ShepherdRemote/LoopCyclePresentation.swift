import Foundation
import ShepherdCore
import ShepherdProtocol

// A Goal loop's cycle, goal and journal as rows: the pick, a suggestion, an ended cycle, a journal entry and
// the list's goal line. One set of values for the Mac's loop page and the iPhone's and iPad's screens; each
// platform draws them its own way.

/// A Goal loop as this client last read it from its host.
public struct LoopRecord: Equatable, Sendable {
    /// Its newest cycles, oldest first.
    public var cycles: [LoopCycle]
    /// Its metric's readings, oldest first.
    public var readings: [LoopReading]
    /// Its journal's newest entries, newest first: a page, and the older pages read since.
    public var journal: [LoopJournalEntry]
    /// Older entries are on the host than `journal` holds (Show older entries).
    public var journalHasMore: Bool
    /// Why part of it couldn't be read: the host's damaged-file message, or skipped journal lines.
    public var problem: String?

    public var latest: LoopCycle? { cycles.last }

    public init(cycles: [LoopCycle] = [], readings: [LoopReading] = [], journal: [LoopJournalEntry] = [], journalHasMore: Bool = false,
                problem: String? = nil) {
        self.cycles = cycles
        self.readings = readings
        self.journal = journal
        self.journalHasMore = journalHasMore
        self.problem = problem
    }
}

/// Retain each uncertain attempt, including older attempts at the same step.
public struct LoopDeliveryReview: Equatable, Sendable, Identifiable {
    public let id: String
    public let title: String
    public let message: String
    public let agent: AgentID?

    /// The run log and cycle window can age out independently. Match only a
    /// known thread, never merge two missing threads into the same attempt.
    public static func history(_ cycles: [LoopCycle], runs: [AutomationRunRow] = []) -> [Self] {
        let steps: [Self] = cycles.reversed().flatMap { cycle in
            cycle.steps.indices.reversed().compactMap { index -> Self? in
                let record = cycle.steps[index]
                guard record.startup?.delivery == .uncertain,
                      [.failed, .interrupted, .stopped].contains(record.state) else { return nil }
                let warning = AutomationStartupIssue.warning(original: record.agentID)
                return Self(id: "\(cycle.id):\(index)", title: "Cycle \(cycle.number) · \(LoopWords.title(record.step))",
                            message: [record.failure, warning].compactMap { $0 }.joined(separator: " "), agent: record.agentID)
            }
        }
        let covered = Set(steps.compactMap(\.agent))
        return steps + runs.compactMap { run in
            guard run.uncertainDelivery, run.agent.map({ !covered.contains($0.agent) }) ?? true,
                  let message = run.failure else { return nil }
            return Self(id: run.id.uuidString, title: run.trigger ?? run.started, message: message, agent: run.agent?.agent)
        }
    }
}

/// What the pick shows of a cycle waiting on its Pick (LoopPick, LoopPickPhone, LoopsPad): every option the host waits on.
public struct LoopPickModel: Equatable, Sendable {
    /// One solved suggestion's options, in letter order. Letters start again at A for each suggestion.
    public struct Group: Equatable, Sendable, Identifiable {
        public var id: String
        /// "Cache tax rates per region"; empty when the host didn't list the suggestion.
        public var title: String
        public var options: [LoopOption]
    }

    /// "Pick how to cache tax rates per region"; "Pick what to build" across suggestions.
    public var title: String
    /// "Checkout latency · cycle 7 · suggestion 1 of 3".
    public var place: String
    /// The one suggestion's case: "The tax service is called on every cart update."
    public var why: String?
    /// The solved suggestions in the cycle's order.
    public var groups: [Group]
    /// The option chosen when the pick opens: the first recommended one.
    public var preselected: String?
    /// The cycle the pick answers, and the revision it was read at.
    public var cycle: LoopCycle

    public var options: [LoopOption] { groups.flatMap(\.options) }
    /// The place and the case as one line.
    public var subtitle: String { place + "." + (why.map { " " + $0 } ?? "") }

    /// Nil unless the cycle waits on a pick with options. A dismissed suggestion's options are left out: the host refuses them.
    public static func make(loop name: String, cycle: LoopCycle?) -> LoopPickModel? {
        guard let cycle, cycle.phase == .picking else { return nil }
        let dismissed = Set(cycle.suggestions.filter { $0.state == .dismissed }.map(\.id))
        let offered = Dictionary(grouping: cycle.options.filter { !dismissed.contains($0.suggestionID) }, by: \.suggestionID)
        guard !offered.isEmpty else { return nil }
        let listed = cycle.suggestions.filter { offered[$0.id] != nil }
        // Options whose suggestion the host didn't list still show, last.
        let unlisted = offered.keys.filter { id in !listed.contains { $0.id == id } }.sorted()
        let groups = (listed.map { ($0.id, $0.title) } + unlisted.map { ($0, "") }).map { id, title in
            Group(id: id, title: title, options: (offered[id] ?? []).sorted { $0.letter < $1.letter })
        }
        var model = LoopPickModel(title: "Pick what to build", place: "\(name) · cycle \(cycle.number)", why: nil, groups: groups,
                                  preselected: groups.flatMap(\.options).first(where: \.recommended)?.id, cycle: cycle)
        if groups.count == 1, let suggestion = listed.first {
            model.title = "Pick how to " + suggestion.title.prefix(1).lowercased() + suggestion.title.dropFirst()
            let index = (cycle.suggestions.firstIndex { $0.id == suggestion.id } ?? 0) + 1
            model.place += " · suggestion \(index) of \(cycle.suggestions.count)"
            model.why = suggestion.impact.isEmpty ? nil : suggestion.impact
        } else {
            model.place += " · \(listed.count) suggestions solved"
        }
        return model
    }

    /// "Build B", or "Build this" for your own words.
    public func buildTitle(chosen: String?, ownWords: Bool) -> String {
        if ownWords { return "Build this" }
        return options.first { $0.id == chosen }.map { "Build \($0.letter)" } ?? "Build"
    }

    /// What picking does, under the options.
    public static let footnote = "Building opens a thread in a new worktree and ends at a pull request. Nothing merges until you review it."
    /// The loop reached another cycle's pick with this one open. Option ids repeat from cycle to cycle, so the choice is dropped.
    public static let movedOn = "This loop moved on to a new cycle. These are its options now."
    public static let goneTitle = "Nothing to pick"
    public static let gone = "This cycle isn't waiting on a pick any more."

    /// Scope, Risk and Expect, where the option says them.
    public static func facts(_ option: LoopOption) -> [(label: String, value: String)] {
        [("Scope", option.scope), ("Risk", option.risk), ("Expect", option.expect)].filter { !$0.1.isEmpty }
    }

    /// The same facts in a line: "5 files · medium risk · −90 to −110 ms", "4 files · low risk · mockup attached".
    public static func factsLine(_ option: LoopOption) -> String {
        [option.scope, option.risk.isEmpty ? "" : "\(option.risk) risk", option.expect, option.designRef == nil ? "" : "mockup attached"]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

/// One of a cycle's suggestions as a row (LoopCycle): how it stands, and what you can do about it.
public struct LoopSuggestionLine: Equatable, Sendable, Identifiable {
    public enum Action: Equatable, Sendable { case pick, explore }

    public var id: String
    public var number: Int
    public var title: String
    public var detail: String
    public var evidence: String?
    /// "3 options", "Explore", "Solving", "Dismissed".
    public var status: String = ""
    public var tone: LoopTone = .normal
    /// "Pick one", "Not solved yet", why it was dismissed.
    public var note: String?
    public var dimmed = false
    public var action: Action?
    public var canDismiss: Bool

    public static func make(_ cycle: LoopCycle, canEdit: Bool) -> [LoopSuggestionLine] {
        cycle.suggestions.enumerated().map { index, suggestion in
            let options = cycle.options.count { $0.suggestionID == suggestion.id }
            var row = LoopSuggestionLine(id: suggestion.id, number: index + 1, title: suggestion.title, detail: suggestion.impact,
                                         evidence: suggestion.evidence.isEmpty ? nil : suggestion.evidence.joined(separator: "   "),
                                         canDismiss: canEdit && suggestion.state == .open && !cycle.phase.isEnded)
            switch suggestion.state {
            case .dismissed:
                (row.status, row.tone, row.dimmed) = ("Dismissed", .quiet, true)
                row.note = suggestion.dismissReason.map { "\u{201C}\($0)\u{201D}" }
            case .exploring:
                (row.status, row.note) = ("Solving", "A Solutions thread works on it")
            case .solved where options > 0:
                (row.status, row.tone) = (LoopWords.options(options), cycle.phase == .picking ? .attention : .normal)
                if cycle.phase == .picking {
                    row.note = "Pick one"
                    row.action = canEdit ? .pick : nil
                }
            case .solved, .open:
                (row.status, row.note) = ("Explore", "Not solved yet")
                row.action = canEdit && !cycle.phase.isEnded ? .explore : nil
                if row.action == nil { row.tone = .quiet }
            }
            return row
        }
    }
}

/// An ended cycle in a line: what it built and what Reflect learned. "PR #311 merged: precompute shipping zones".
public struct LoopCycleSummary: Equatable, Sendable, Identifiable {
    /// The cycle's number.
    public var id: Int
    public var title: String
    public var detail: String?

    public static func make(_ cycle: LoopCycle, unit: String) -> LoopCycleSummary {
        let option = cycle.pick?.optionID.flatMap { id in cycle.options.first { $0.id == id } }
        let what = option.map { ": " + $0.title.prefix(1).lowercased() + $0.title.dropFirst() } ?? ""
        let pr = LoopWords.pullRequestNumber(cycle.pullRequestURL)
        let title: String = switch (cycle.phase, cycle.prState) {
        case (_, .merged?): "PR \(pr.map { "#\($0)" } ?? "") merged\(what)"
        case (_, .closed?): "Rejected\(what)"
        case (.nothingToDo, _): "Nothing to do"
        case (.failed, _): "Failed"
        case (.stopped, _): "Stopped"
        case (.interrupted, _): "Interrupted"
        default: option.map { "Built \($0.title)" } ?? "Done"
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
        return LoopCycleSummary(id: cycle.number, title: title, detail: detail)
    }
}

/// A journal entry as a row: "Cycle 6 · PR #311 merged" over its detail, with the day it happened.
public struct LoopEntryLine: Equatable, Sendable, Identifiable {
    public var id: UUID
    public var at: Double
    public var kind: LoopJournalEntry.Kind
    public var day: String
    public var time: String?
    public var title: String
    public var detail: String?
    public var pinned: Bool

    public static func make(_ entry: LoopJournalEntry, now: Date = Date(), calendar: Calendar = .current) -> LoopEntryLine {
        let (day, time) = LoopWords.journalDay(entry.at, now: now, calendar: calendar)
        let title: String = switch entry.kind {
        case .lesson: "Lesson" + (entry.cycle.map { " · cycle \($0)" } ?? "")
        default: (entry.cycle.map { "Cycle \($0) · " } ?? "") + entry.text
        }
        return LoopEntryLine(id: entry.id, at: entry.at, kind: entry.kind, day: day, time: time, title: title,
                             detail: entry.kind == .lesson ? entry.text : entry.detail, pinned: entry.pinned)
    }
}

/// A Goal loop in the list: its goal, its value now, and what it waits on.
public struct LoopGoalLine: Equatable, Sendable {
    public var goal: String
    /// "412", with its unit beside it.
    public var now: String?
    public var unit: String?
    /// "Pick waits on you, 2h", "Goal met, watching"; nil until the host's cycles were read.
    public var last: String?
    public var lastTone: LoopTone

    public init(goal: String, now: String? = nil, unit: String? = nil, last: String? = nil, lastTone: LoopTone = .quiet) {
        self.goal = goal
        self.now = now
        self.unit = unit
        self.last = last
        self.lastTone = lastTone
    }

    public static func make(_ spec: LoopSpec, record: LoopRecord?, now: Date = Date()) -> LoopGoalLine {
        let readings = record?.readings ?? []
        let latest = LoopWords.values(readings).last
        let goal = LoopWords.goalState(spec, cycles: record?.cycles ?? [], readings: readings)
        let (last, tone) = LoopWords.last(spec, cycle: record?.latest, goal: goal, now: now)
        return LoopGoalLine(goal: spec.goal, now: latest.map { LoopWords.number($0.value) }, unit: latest == nil ? nil : spec.metric?.unit,
                            last: record == nil ? nil : last, lastTone: tone)
    }

    /// "p95 checkout latency under 300 ms · now 412 ms", where the goal and the value share a line.
    public var goalNow: String {
        [goal, now.map { "now " + $0 + LoopWords.unitSuffix(unit ?? "") }].compactMap { $0 }.joined(separator: " · ")
    }
}

extension LoopWords {
    /// "3 options", "1 option".
    public static func options(_ count: Int) -> String { "\(count) option\(count == 1 ? "" : "s")" }

    /// What a finished Suggest or Solutions step came to: "3 suggestions", "3 options for “Cache tax rates”".
    public static func outcome(_ step: LoopStep, of cycle: LoopCycle) -> String? {
        switch step {
        case .suggest where !cycle.suggestions.isEmpty:
            return "\(cycle.suggestions.count) suggestion\(cycle.suggestions.count == 1 ? "" : "s")"
        case .solutions:
            guard let solved = cycle.suggestions.first(where: { s in cycle.options.contains { $0.suggestionID == s.id } }) else { return nil }
            return options(cycle.options.count { $0.suggestionID == solved.id }) + " for “\(solved.title)”"
        default: return nil
        }
    }

    /// A loop that never ran a cycle.
    public static let noCycles = "No cycles yet. Run now starts the first: Suggest reads the goal, the metric and its signals."
    /// A journal with no entries.
    public static let noEntries = "Nothing yet. Cycles, picks, readings and lessons land here."
}
