import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// What the lead's composer decides from the host's read and its model listing: pure values, no views, so the wording of its
/// controls is checked without a simulator (`OrchestratorComposerCheck`).
enum OrchestratorComposerPolicy {
    /// A message that is only "stop" or "stop <initiative>": the host reads it as the Stop it is, so it is never held behind a
    /// message still on its way (`OrchestratorClient.send(to:text:images:)` makes the same choice).
    static func isStop(_ text: String) -> Bool {
        let lowered = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lowered == "stop" || lowered.hasPrefix("stop ")
    }

    /// The thinking levels the listing offers `model` (nil: the host's default), as pi spells them. None until the listing is read,
    /// and none for a model without reasoning.
    static func levels(model: String?, catalog: ModelListing?) -> [String] {
        guard let catalog else { return [] }
        return catalog.offeredThinkingLevels(model).map(\.rawValue)
    }

    /// The picker's thinking menu: empty (the section is not drawn) unless the model takes more than Off.
    static func menu(levels: [String]) -> [NativeThinkingLevel] {
        levels.contains { $0 != "off" } ? NativeThinkingLevel.levels(levels) : []
    }

    /// The lead is working or has engineers working and has not been stopped: the composer's corner is Stop while nothing is typed.
    static func running(_ lead: OrchestratorSummary?) -> Bool {
        guard let lead else { return false }
        return (lead.leadBusy == true || lead.working > 0) && !lead.stopped
    }

    /// "1 image" / "2 images" under a message that carried attachments; nil for none or when the host did not say.
    static func imageLabel(_ count: Int?) -> String? {
        guard let count, count > 0 else { return nil }
        return count == 1 ? "1 image" : "\(count) images"
    }

    /// The conversation's own composer key: no ordinary thread has it, so nothing an ordinary thread offers reaches an agent.
    static func agent(_ lead: OrchestratorID) -> AgentID { AgentID(rawValue: "orchestrator:\(lead.rawValue)") }
}
