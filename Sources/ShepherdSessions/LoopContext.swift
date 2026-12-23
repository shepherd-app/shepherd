import Foundation
import ShepherdCore
import ShepherdRemote

/// What an agent (`loop_list`, `loop_read`) and anything outside Shepherd (`shepherd-cli loop`) are told of loops, from what the host
/// keeps: the same words both ways. Pure.
public enum LoopContext {
    /// How many journal entries, newest, `text` reads.
    public static let journalLimit = 200

    /// Every loop, one line each: its id, name, shape, whether it is off, a goal loop's goal and its latest cycle.
    public static func list(_ automations: [Automation], latest: (AutomationID) -> LoopCycle?) -> String {
        guard !automations.isEmpty else { return "no loops" }
        return automations.map { automation in
            var line = "\(automation.id.rawValue)  \(automation.name)  [\(automation.isGoalLoop ? "goal" : "run")\(automation.enabled ? "" : ", off")]"
            if let spec = automation.loop {
                line += "  goal: \(spec.goal.prefix(120))"
                if let cycle = latest(automation.id) {
                    line += "  · cycle \(cycle.number) \(cycle.phase.rawValue)"
                }
            }
            return line
        }.joined(separator: "\n")
    }

    /// A loop as `loop_read` gives it: a goal loop's goal, metric and trend, its current cycle with its suggestions and options (and
    /// what a pick needs), its open pull requests and its journal digest; a run loop's prompt. `cycles` oldest first, `journal` oldest
    /// first (the newest `journalLimit`).
    public static func text(_ automation: Automation, cycles: [LoopCycle], readings: [LoopReading], journal: [LoopJournalEntry],
                            now: Date) -> String {
        guard let spec = automation.loop else {
            return "\(automation.name) is a run loop: each event starts one thread with its prompt.\nPrompt:\n\(automation.prompt)"
        }
        var text = "\(automation.name) (\(automation.id.rawValue)) · goal loop\(automation.enabled ? "" : " · off")\n"
        if let cycle = cycles.last {
            text += "\nCycle \(cycle.number) (id \(cycle.id.uuidString), revision \(cycle.revision)): \(cycle.phase.rawValue)"
            if let trigger = cycle.trigger { text += ", started by \(LoopPrompt.fenceSafe(trigger))" }
            text += "\n"
            for step in cycle.steps {
                // A step another Mac of the Fleet runs says where.
                text += "- \(LoopWords.title(step.step)): \(step.state.rawValue)\(step.host.map { " on \(LoopPrompt.fenceSafe($0))" } ?? "")"
                    + "\(step.failure.map { " (\($0))" } ?? "")\n"
            }
            for suggestion in cycle.suggestions {
                text += "- suggestion \(suggestion.id) [\(suggestion.state.rawValue)]: \(LoopPrompt.fenceSafe(suggestion.title))\n"
                for option in cycle.options where option.suggestionID == suggestion.id {
                    text += "  - option \(option.id) (\(option.letter))\(option.recommended ? " recommended" : ""): \(LoopPrompt.fenceSafe(option.title))\n"
                }
            }
            if cycle.phase == .picking {
                text += "Waiting for a pick: loop_pick with cycleID \(cycle.id.uuidString), revision \(cycle.revision) and an optionID.\n"
            }
            if let url = cycle.pullRequestURL { text += "Pull request: \(url) (\(cycle.prState?.rawValue ?? "open"))\n" }
        } else {
            text += "\nNo cycles yet.\n"
        }
        text += "\n" + LoopPrompt.digest(spec: spec, readings: readings, journal: journal,
                                        openPRs: cycles.filter { $0.prState == .open }.compactMap(\.pullRequestURL), now: now)
        return text
    }
}
