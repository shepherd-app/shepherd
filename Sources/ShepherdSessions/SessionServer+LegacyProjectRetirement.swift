import Foundation
import ShepherdCore
import ShepherdProtocol

extension SessionServer {
    /// The cutover switch. While false a host serves logical Projects as it always has. Flip it to retire
    /// them: the production server (`SessionServer.shared`) then freezes every legacy Project record at load
    /// (`LegacyProjectFreeze`), serves none of them and writes them back untouched. A development build can
    /// opt in without a code change by launching with `SHEPHERD_RETIRE_LOGICAL_PROJECTS=1`.
    static let retirementCutover = false
    public static let retiresLogicalProjectsByDefault =
        retirementCutover || ProcessInfo.processInfo.environment["SHEPHERD_RETIRE_LOGICAL_PROJECTS"] == "1"

    static let projectsRetiredMessage = "Projects have been replaced by Orchestrators. Existing Projects are kept, unchanged, and are not run."

    /// What a retired host withholds from `hello` and capability changes: the logical Project feature,
    /// not `projects.v1` and the other Space-level project capabilities, which are not that feature.
    static let logicalProjectCapabilities: Set<String> = [
        RemoteProtocol.logicalProjectsCapability, RemoteProtocol.logicalProjectAutomationsCapability,
        RemoteProtocol.logicalProjectArchiveCapability, RemoteProtocol.logicalProjectFilesCapability,
        RemoteProtocol.logicalProjectRuntimeCapability, RemoteProtocol.projectConversationThinkingCapability,
        RemoteProtocol.projectWorkerCapability, RemoteProtocol.projectMessageImagesCapability,
        RemoteProtocol.projectUsageCapability, RemoteProtocol.projectResultCapability,
        RemoteProtocol.projectExecutionCapability, RemoteProtocol.projectWorktreesCapability,
        RemoteProtocol.projectPublicationsCapability, RemoteProtocol.projectPlacementCapability,
        RemoteProtocol.projectSummariesCapability, RemoteProtocol.projectsExperimentCapability,
    ]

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
