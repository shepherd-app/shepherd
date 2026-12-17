import Foundation
import ShepherdCore
import ShepherdProtocol

extension SessionServer {
    /// Production freezes legacy records at load, even when Orchestrators are off.
    /// Only compatibility fixtures opt into the previous host behavior.
    public static let retiresLogicalProjectsByDefault = true

    static let projectsRetiredMessage = "Projects have been replaced by Orchestrators. Existing Projects are kept, unchanged, and are not run."

    static let logicalProjectCapabilities = RemoteProtocol.logicalProjectCapabilities

    /// The retired agents, which are not in the workspace but whose per-agent files (recovery checkpoints,
    /// change turns, run history, design reference copies) startup pruning must not treat as orphans.
    var retiredAgentIDs: Set<AgentID> {
        Set((store.legacyFreeze?.frozenAgentIDs ?? []).map { AgentID(rawValue: $0) })
    }

    var retiredDesignPayloads: [AgentID: Set<UUID>] {
        (store.legacyFreeze?.frozenDesignPayloads ?? [:]).reduce(into: [:]) { $0[AgentID(rawValue: $1.key)] = $1.value }
    }

    /// Every entry to the logical Project runtime, including the ones that act on a receipt that is already
    /// kept (pause, cancel, snapshot), which `requireProjectsEnabled` alone does not stop. A request that
    /// was in flight when the host started retired is refused here too, before it touches any record.
    func requireLogicalProjectsNotRetired() throws {
        if retiresLogicalProjects { throw LogicalProjectsError("retired", Self.projectsRetiredMessage) }
    }
}
