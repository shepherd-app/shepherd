import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI

// The rows only the iPhone and iPad draw of Goal loops (LoopsPhone, LoopPhone). What both platforms say of a
// goal, a pick, a suggestion, a cycle or a journal entry is ShepherdRemote's (`LoopCyclePresentation`).

/// A loop whose cycle waits on your Pick, at the top of the list (Needs you).
struct LoopPickLine: Equatable, Identifiable {
    var key: AutomationKey
    var name: String
    /// "Cycle 7 · 3 options for Cache tax rates".
    var line: String
    var id: AutomationKey { key }

    static func make(_ key: AutomationKey, name: String, cycle: LoopCycle) -> LoopPickLine? {
        guard cycle.phase == .picking else { return nil }
        let what = LoopPickModel.make(loop: name, cycle: cycle).map { pick in
            LoopWords.options(pick.options.count) + " for " + (pick.groups.count == 1 ? pick.groups[0].title : "\(pick.groups.count) suggestions")
        } ?? "Pick an option"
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
    /// "Done, 4m", "Waits on you"; nil for a step not reached yet (its words are the detail).
    var word: String?
    var id: LoopStep { cell.step }

    static func make(_ cycle: LoopCycle, now: Date = Date(), startup: AutomationStartup = .init()) -> [LoopStepLine] {
        LoopWords.steps(cycle, now: now, startup: startup).map { cell in
            guard cell.state != .later else { return LoopStepLine(cell: cell, detail: cell.word, word: nil) }
            if cell.state == .failed {
                return LoopStepLine(cell: cell, detail: cell.word, word: cell.actionTitle)
            }
            let picked = cycle.pick?.optionID.flatMap { id in cycle.options.first { $0.id == id } }
            let detail: String
            switch cell.step {
            case .suggest:
                detail = LoopWords.outcome(.suggest, of: cycle) ?? ""
            case .solutions:
                detail = LoopWords.outcome(.solutions, of: cycle) ?? cycle.suggestions.first { $0.state == .exploring }?.title ?? ""
            case .pick:
                detail = cell.state == .current ? "Choose what to build"
                    : picked.map { "\($0.letter) · \($0.title)" } ?? cycle.pick?.text ?? cell.word
            case .build:
                detail = picked.map { "\($0.letter) · \($0.title)" } ?? "Your own words"
            case .reflect:
                detail = cycle.reflection?.lesson ?? "Reads the metric after the merge"
            case .run:
                detail = cell.word
            }
            return LoopStepLine(cell: cell, detail: detail.isEmpty ? cell.word : detail, word: cell.word)
        }
    }
}
