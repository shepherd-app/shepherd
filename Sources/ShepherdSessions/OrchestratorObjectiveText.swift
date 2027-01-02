import Foundation
import ShepherdCore

/// Concise formatting for persistent objectives in `orchestrator_status` and follow-through reminders.
enum OrchestratorObjectiveText {
    static func word(_ state: OrchestratorObjective.State) -> String {
        switch state {
        case .open: "open"
        case .needsYou: "needs the person"
        case .done: "done"
        case .stopped: "stopped"
        }
    }

    static func line(_ objective: OrchestratorObjective, in lead: OrchestratorLead, agents: [Agent]) -> String {
        var parts = ["O\(objective.id) [\(objective.kind.rawValue)] \(objective.title)", word(objective.state)]
        if !objective.workIDs.isEmpty {
            let summary = objective.workIDs.map { workBadge($0, objective: objective, in: lead, agents: agents) }.joined(separator: ", ")
            parts.append("work: \(summary)")
        }
        if !objective.blockers.isEmpty {
            parts.append("blockers: " + objective.blockers.joined(separator: "; "))
        }
        if let next = objective.nextAction, !next.isEmpty {
            parts.append("next: \(next)")
        }
        if let note = objective.note, !note.isEmpty {
            parts.append(note)
        }
        return parts.joined(separator: " | ")
    }

    static func boardSection(_ lead: OrchestratorLead, agents: [Agent]) -> [String] {
        guard !lead.objectives.isEmpty else { return [] }
        let open = lead.objectives.filter(\.state.isOpen)
        let settled = lead.objectives.filter { !$0.state.isOpen }
        var lines: [String] = []
        if !open.isEmpty {
            lines += ["", "Objectives:"] + open.map { line($0, in: lead, agents: agents) }
        }
        if !settled.isEmpty {
            lines += ["", "Latest settled objectives:"] + settled.suffix(4).map { line($0, in: lead, agents: agents) }
        }
        return lines
    }

    static func detail(_ objective: OrchestratorObjective, in lead: OrchestratorLead, agents: [Agent]) -> String {
        var lines = [line(objective, in: lead, agents: agents)]
        lines.append("Goal: \(objective.goal)")
        if objective.workIDs.isEmpty {
            lines.append("Linked work: none")
        } else {
            lines.append("Linked work:")
            for wid in objective.workIDs {
                if let item = lead[wid] {
                    lines.append("- " + OrchestratorText.line(item, in: lead, agents: agents))
                } else {
                    lines.append("- " + workBadge(wid, objective: objective, in: lead, agents: agents))
                }
            }
        }
        if !objective.attemptedSteps.isEmpty {
            lines.append("Attempted steps:")
            for step in objective.attemptedSteps {
                lines.append("- \(step)")
            }
        }
        if !objective.blockers.isEmpty {
            lines.append("Remaining blockers:")
            for blocker in objective.blockers {
                lines.append("- \(blocker)")
            }
        }
        if let next = objective.nextAction, !next.isEmpty {
            lines.append("Next action: \(next)")
        }
        if let note = objective.note, !note.isEmpty {
            lines.append("Note: \(note)")
        }
        return lines.joined(separator: "\n")
    }

    static func reminderSection(_ objectives: [OrchestratorObjective], in lead: OrchestratorLead, agents: [Agent]) -> String {
        objectives.map { obj in
            var line = self.line(obj, in: lead, agents: agents)
            line += "\n  Goal: \(obj.goal)"
            if let lastStep = obj.attemptedSteps.last {
                line += "\n  Last step: \(lastStep)"
            }
            return line
        }.joined(separator: "\n")
    }

    private static func workBadge(_ wid: Int, objective: OrchestratorObjective, in lead: OrchestratorLead, agents: [Agent]) -> String {
        if let item = lead[wid] {
            let state = lead.reviewStage(for: wid, agents: agents)?.rawValue
                ?? (item.isPending ? "pending" : OrchestratorText.word(item.state))
            return "W\(wid) (\(item.kind.rawValue), \(state))"
        }
        if objective.mergedWorkIDs.contains(wid) { return "W\(wid) (trimmed, merged)" }
        if objective.completedWorkIDs.contains(wid) { return "W\(wid) (trimmed, done)" }
        return "W\(wid) (trimmed)"
    }
}
