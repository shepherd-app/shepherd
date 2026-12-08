import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI

// What the iPhone and iPad draw of Goal loops (LoopsPhone, LoopPhone, LoopPickPhone, LoopsPad), made
// from a loop as its host saved it and its cycles, readings and journal as the host last sent them.
// The words are the Mac's (`LoopWords`); the shapes are the touch boards'.

/// A Goal loop's row in the list: its name, its goal and value now, and what it waits on.
struct LoopGoalLine: Equatable {
    /// "p95 checkout latency under 300 ms · now 412 ms".
    var goal: String
    /// "Pick waits on you, 2h", "Goal met, watching".
    var last: String
    var lastTone: LoopTone

    static func make(_ spec: LoopSpec, record: LoopRecord?, now: Date = Date()) -> LoopGoalLine {
        let readings = record?.readings ?? []
        let value = LoopWords.values(readings).last.map { LoopWords.metric($0.value, unit: spec.metric?.unit ?? "") }
        let goal = [spec.goal, value.map { "now \($0)" }].compactMap { $0 }.joined(separator: " · ")
        let state = LoopWords.goalState(spec, cycles: record?.cycles ?? [], readings: readings)
        let (last, tone) = LoopWords.last(spec, cycle: record?.latest, goal: state, now: now)
        return LoopGoalLine(goal: goal, last: last, lastTone: tone)
    }
}

/// A loop whose cycle waits on your Pick, at the top of the list (Needs you).
struct LoopPickLine: Equatable, Identifiable {
    var key: AutomationKey
    var name: String
    /// "Cycle 7 · 3 options for Cache tax rates".
    var line: String
    var id: AutomationKey { key }

    static func make(_ key: AutomationKey, name: String, cycle: LoopCycle) -> LoopPickLine? {
        guard cycle.phase == .picking else { return nil }
        let pick = LoopPickModel.make(cycle)
        let what = pick.map { "\($0.options.count) option\($0.options.count == 1 ? "" : "s") for \($0.title)" } ?? "Pick an option"
        return LoopPickLine(key: key, name: name, line: "Cycle \(cycle.number) · \(what)")
    }
}

/// The day's digest as one row: "Checkout latency 418 → 412 ms · Security PR merged · …".
enum LoopDigestLine {
    static func make(_ digests: [LoopDigest]) -> String? {
        let parts = digests.flatMap(\.items).map { item -> String in
            if let metric = item.metric, let change = item.change, change != 0 {
                return "\(item.name) \(LoopWords.number(metric - change)) → \(LoopWords.metric(metric, unit: item.unit ?? ""))"
            }
            if item.picksWaiting > 0 { return "\(item.name) pick waits" }
            if item.prsMerged > 0 { return "\(item.name) PR merged" }
            if item.prsOpened > 0 { return "\(item.name) PR opened" }
            if let lesson = item.lessons.first { return "\(item.name): \(lesson)" }
            return "\(item.name) \(item.cycles) cycle\(item.cycles == 1 ? "" : "s")"
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// One of a cycle's five steps as a row of the Cycle card (LoopPhone): its title, what it did or
/// waits for, how it stands trailing, and what a tap does.
struct LoopStepLine: Equatable, Identifiable {
    var cell: LoopStepCell
    /// "3 suggestions", "3 options · Cache tax rates", "Choose what to build", "After your pick".
    var detail: String
    /// "Done, 4m", "Asks you"; nil for a step not reached yet (its words are the detail).
    var word: String?
    var id: LoopStep { cell.step }

    static func make(_ cycle: LoopCycle, now: Date = Date()) -> [LoopStepLine] {
        LoopWords.steps(cycle, now: now).map { cell in
            guard cell.state != .later else { return LoopStepLine(cell: cell, detail: cell.word, word: nil) }
            let picked = cycle.pick?.optionID.flatMap { id in cycle.options.first { $0.id == id } }
            let detail: String
            var word = cell.word
            switch cell.step {
            case .suggest:
                detail = "\(cycle.suggestions.count) suggestion\(cycle.suggestions.count == 1 ? "" : "s")"
            case .solutions:
                let explored = cycle.suggestions.first { $0.state == .solved || $0.state == .exploring }
                let count = cycle.options.count { $0.suggestionID == explored?.id }
                detail = [count > 0 ? "\(count) option\(count == 1 ? "" : "s")" : nil, explored?.title].compactMap { $0 }.joined(separator: " · ")
            case .pick:
                if cell.state == .current {
                    detail = "Choose what to build"
                    // The touch boards say what the step asks: it asks you.
                    word = "Asks you"
                } else {
                    detail = picked.map { "\($0.letter) · \($0.title)" } ?? cycle.pick?.text ?? cell.word
                    word = cycle.pick?.by == .auto ? "Recommended" : "You picked"
                }
            case .build:
                detail = picked.map { "\($0.letter) · \($0.title)" } ?? "Your own words"
            case .reflect:
                detail = cycle.reflection?.lesson ?? "Reads the metric after the merge"
            case .run:
                detail = cell.word
            }
            return LoopStepLine(cell: cell, detail: detail.isEmpty ? cell.word : detail, word: word)
        }
    }
}

/// A waiting Pick (LoopPickPhone, LoopsPad's inline pick): the suggestion it solves, why, and its
/// options with their facts.
struct LoopPickModel: Equatable {
    struct Option: Equatable, Identifiable {
        var id: String
        var letter: String
        var title: String
        var summary: String
        /// "5 files · medium risk · −90 to −110 ms", "4 files · low risk · mockup attached".
        var facts: String
        var recommended: Bool
    }

    /// "Cache tax rates".
    var title: String
    /// The suggestion's case: its expected impact, else its first evidence.
    var lead: String?
    var options: [Option]
    /// The option chosen when the sheet opens: the recommended one, else the first.
    var preselected: String?

    static func make(_ cycle: LoopCycle) -> LoopPickModel? {
        guard !cycle.options.isEmpty else { return nil }
        // The options waiting: those of the newest suggestion solved, in letter order.
        let solved = cycle.suggestions.filter { suggestion in suggestion.state == .solved && cycle.options.contains { $0.suggestionID == suggestion.id } }
        let suggestionID = solved.last?.id ?? cycle.options.last?.suggestionID
        let suggestion = cycle.suggestions.first { $0.id == suggestionID }
        let options = cycle.options.filter { $0.suggestionID == suggestionID }.sorted { $0.letter < $1.letter }.map { option in
            Option(id: option.id, letter: option.letter, title: option.title, summary: option.summary,
                   facts: [option.scope, option.risk.isEmpty ? nil : "\(option.risk) risk", option.expect,
                           option.designRef == nil ? nil : "mockup attached"]
                       .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "),
                   recommended: option.recommended)
        }
        let lead = suggestion.map { $0.impact.isEmpty ? $0.evidence.first : $0.impact } ?? nil
        return LoopPickModel(title: suggestion?.title ?? "Pick an option", lead: lead, options: options,
                             preselected: options.first(where: \.recommended)?.id ?? options.first?.id)
    }
}

/// A journal entry as a row (LoopPhone's Journal, LoopJournalScreen): "Cycle 6 · PR #311 merged" over
/// its detail, with the day it happened.
struct LoopEntryLine: Equatable, Identifiable {
    var id: UUID
    var kind: LoopJournalEntry.Kind
    var day: String
    var time: String?
    var title: String
    var detail: String?
    var pinned: Bool

    static func make(_ entry: LoopJournalEntry, now: Date = Date()) -> LoopEntryLine {
        let (day, time) = LoopWords.journalDay(entry.at, now: now)
        let title: String = switch entry.kind {
        case .lesson: "Lesson" + (entry.cycle.map { " · cycle \($0)" } ?? "")
        // "Cycle 7 started" already names its cycle.
        default: (entry.cycle.flatMap { entry.text.hasPrefix("Cycle \($0)") ? nil : "Cycle \($0) · " } ?? "") + entry.text
        }
        return LoopEntryLine(id: entry.id, kind: entry.kind, day: day, time: time, title: title,
                             detail: entry.kind == .lesson ? entry.text : entry.detail, pinned: entry.pinned)
    }
}

/// The last cycle that ended, in a line (LoopPhone's Journal): "Cycle 6 · PR #311 merged" over
/// "Helped, −38 ms · Per-region lookups dominate p95".
struct LoopCycleLine: Equatable {
    var title: String
    var detail: String?

    static func make(_ cycles: [LoopCycle], unit: String) -> LoopCycleLine? {
        guard let cycle = cycles.last(where: { $0.phase.isEnded }) else { return nil }
        let pr = LoopWords.pullRequestNumber(cycle.pullRequestURL).map { "PR #\($0)" } ?? "Its PR"
        let what: String = switch (cycle.phase, cycle.prState) {
        case (_, .merged?): "\(pr) merged"
        case (_, .closed?): "\(pr) closed"
        case (.nothingToDo, _): "Nothing to do"
        case (.failed, _): "Failed"
        case (.stopped, _): "Stopped"
        case (.interrupted, _): "Interrupted"
        default: "Done"
        }
        var detail: String?
        if let reflection = cycle.reflection {
            let outcome: String = switch reflection.outcome {
            case .helped: "Helped"
            case .noChange: "No change"
            case .hurt: "Hurt"
            case .rejected: "Rejected"
            }
            let change = reflection.before.flatMap { before in reflection.after.map { LoopWords.change($0 - before, unit: unit) } }
            detail = [[outcome, change].compactMap { $0 }.joined(separator: ", "), reflection.lesson.isEmpty ? nil : reflection.lesson]
                .compactMap { $0 }.joined(separator: " · ")
        }
        return LoopCycleLine(title: "Cycle \(cycle.number) · \(what)", detail: detail)
    }
}
