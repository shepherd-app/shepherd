import Foundation
import ShepherdCore

/// What the digest reads of one loop: its journal and readings since the window opened, and its
/// cycles. The host gathers it from `LoopStore` on the server queue.
public struct LoopHistory: Sendable, Equatable {
    public var journal: [LoopJournalEntry]
    /// Oldest first.
    public var readings: [LoopReading]
    /// Oldest first.
    public var cycles: [LoopCycle]

    public init(journal: [LoopJournalEntry] = [], readings: [LoopReading] = [], cycles: [LoopCycle] = []) {
        self.journal = journal
        self.readings = readings
        self.cycles = cycles
    }
}

extension LoopDigest {
    /// The local hour the day's digest is built.
    static let hour = 9

    /// One loop's part of the digest.
    struct Loop {
        var automation: Automation
        var history: LoopHistory
        var goalState: LoopGoalState?
    }

    /// The digest for `day`, from what happened since `since` (seconds since 1970), with no model:
    /// per loop, the metric now and its change, cycles started, PRs opened and merged, picks
    /// waiting, lessons and the goal's state when it is news. Only loops where something changed are in it; a quiet day is nil.
    static func build(day: String, at: Date, since: Double, loops: [Loop]) -> LoopDigest? {
        var items: [Item] = []
        for loop in loops {
            let journal = loop.history.journal.filter { $0.at >= since }
            func count(_ kind: LoopJournalEntry.Kind) -> Int { journal.filter { $0.kind == kind }.count }
            let values = loop.history.readings.filter { $0.value != nil }.sorted { $0.at < $1.at }
            let now = values.last
            // Yesterday's reading: the last before the window, or the window's first.
            let before = values.last { $0.at < since } ?? values.first { $0.at >= since && $0.at != now?.at }
            let change = now?.value.flatMap { value in before?.value.map { value - $0 } }
            var item = Item(automationID: loop.automation.id, name: loop.automation.name, metric: now?.value, change: change,
                            unit: loop.automation.loop?.metric?.unit, cycles: loop.history.cycles.filter { $0.startedAt >= since }.count,
                            prsOpened: count(.prOpened), prsMerged: count(.prMerged),
                            picksWaiting: loop.history.cycles.filter { $0.phase == .picking }.count,
                            lessons: journal.filter { $0.kind == .lesson }.map(\.text))
            if item.unit?.isEmpty == true { item.unit = nil }
            // The goal's state where it is news: met, or slipped since yesterday. A loop still
            // short of its target says so with its number.
            let goalChanged = count(.goalMet) + count(.goalSlipped) > 0
            item.goalState = loop.goalState == .met || (loop.goalState == .slipped && count(.goalSlipped) > 0) ? loop.goalState : nil
            let changed = item.cycles > 0 || item.prsOpened > 0 || item.prsMerged > 0 || !item.lessons.isEmpty
                || goalChanged || (change ?? 0) != 0
            if changed { items.append(item) }
        }
        guard !items.isEmpty else { return nil }
        return LoopDigest(day: day, builtAt: at.timeIntervalSince1970, items: items)
    }

    /// One line per loop, in the Loops page's words: "Checkout latency: 418 → 412 ms · pick waits".
    var lines: [String] { items.map(\.line) }

    /// A number as the digest shows it: at most two decimals, none when whole, then the unit
    /// ("412 ms", "97%", "1 alert").
    static func format(_ value: Double, unit: String?) -> String {
        var number = String(format: "%.2f", value)
        while number.hasSuffix("0") { number.removeLast() }
        if number.hasSuffix(".") { number.removeLast() }
        if number == "-0" { number = "0" }
        guard var unit = unit?.trimmingCharacters(in: .whitespaces), !unit.isEmpty else { return number }
        if unit == "%" { return number + unit }
        // "1 alert", not "1 alerts"; "ms" stays.
        if abs(value) == 1, unit.count > 2, unit.hasSuffix("s"), !unit.hasSuffix("ss") { unit.removeLast() }
        return "\(number) \(unit)"
    }
}

extension LoopDigest.Item {
    /// "Checkout latency: 418 → 412 ms · pick waits", "CI health: 97% · goal met".
    var line: String {
        var parts: [String] = []
        if let metric {
            if let change, change != 0 {
                parts.append("\(LoopDigest.format(metric - change, unit: nil)) → \(LoopDigest.format(metric, unit: unit))")
            } else {
                parts.append(LoopDigest.format(metric, unit: unit))
            }
        }
        func counted(_ count: Int, _ one: String, _ many: String) {
            if count == 1 { parts.append(one) } else if count > 1 { parts.append("\(count) \(many)") }
        }
        switch goalState {
        case .met?: parts.append("goal met")
        case .slipped?: parts.append("slipped")
        default: break
        }
        counted(picksWaiting, "pick waits", "picks wait")
        counted(prsMerged, "PR merged", "PRs merged")
        counted(prsOpened, "PR opened", "PRs opened")
        counted(cycles, "1 cycle", "cycles")
        counted(lessons.count, "1 lesson", "lessons")
        return parts.isEmpty ? name : "\(name): \(parts.joined(separator: " · "))"
    }
}
