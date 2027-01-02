import Foundation
import ShepherdCore
import ShepherdProtocol

/// Decides whether a finished (non-failure, non-question) turn or confirmed delayed merge
/// for an Orchestrator lead or worker should surface a user notification.
///
/// Rules:
/// - Ordinary threads and direct user chat are never suppressed.
/// - Genuine failures and questions/permissions are handled before this policy and are never suppressed.
/// - Classification relies strictly on trusted host provenance (`TurnProvenance`), never pasted text
///   prefixes, user message counts, or absent/paged snapshots. Uncertain turns always notify.
/// - Routine worker turns with trusted host provenance belong to the owning Orchestrator lead and stay quiet.
/// - Internal lead wakes surface confirmed shipped outcomes (`.merged` with `pullRequest?.merged == true`,
///   or finished `.research` when no active work remains) and actionable blockers (`.needsYou` / `.failed`)
///   once per meaningful transition identity. Intermediate progress, unmerged `.done` changes, intermediate
///   research while active work runs, and idle `.inReview` boards stay quiet.
/// - Seen milestone state is pruned to currently live work rows and live leads, keeping memory bounded
///   and allowing recurring blockers to notify again after leaving and re-entering `.needsYou`/`.failed`.
struct OrchestratorNotificationPolicy: Sendable {
    enum TurnProvenance: Equatable, Sendable {
        /// Host proved the turn came from an internal Orchestrator wake or worker dispatch.
        case internalOrchestrator
        /// Direct user chat, or provenance could not be proven (fail open: notify).
        case personOrUncertain
    }

    struct MilestoneIdentity: Equatable, Hashable, Sendable {
        let state: OrchestratorWork.State
        /// Meaningful transition discriminator (PR number + head for merges, blocker detail for needsYou/failed).
        /// Never uses metadata timestamps (`updatedAt`) so unrelated edits do not re-trigger alerts.
        let discriminator: String
    }

    /// Currently active, already-surfaced milestones per live lead, keyed by work ID.
    /// Pruned against live `lead.work` on every observation so cleared/trimmed/resumed rows drop out.
    private var activeMilestones: [AgentID: [Int: MilestoneIdentity]] = [:]

    /// Seeds already-settled/delivered milestones from a loaded workspace so a restart does not
    /// re-notify outcomes or blockers that were already visible before launch.
    /// Explicitly excludes work with pending `updates` or `awaitingAttention` so undelivered
    /// pre-restart outcomes and blockers still notify once after restart.
    mutating func seed(_ state: ShepherdState) {
        let liveLeads = Set(state.agents.compactMap { $0.orchestrator == nil ? nil : $0.id })
        activeMilestones = activeMilestones.filter { liveLeads.contains($0.key) }
        for agent in state.agents where agent.orchestrator != nil {
            guard let lead = agent.orchestrator else { continue }
            let excluded = Self.undeliveredWorkIDs(in: lead)
            let milestones = Self.notifiableMilestones(in: lead).filter { !excluded.contains($0.key) }
            activeMilestones[agent.id] = milestones
        }
    }

    /// Marks the lead's currently settled, delivered milestones as seen (e.g., when the person
    /// views an idle lead or watches a turn finish). Never consumes milestones while the lead
    /// is actively working or still has undelivered updates/reminders for those items.
    mutating func noteSeen(agent: Agent) {
        guard agent.status != .working, let lead = agent.orchestrator else { return }
        let excluded = Self.undeliveredWorkIDs(in: lead)
        let current = Self.notifiableMilestones(in: lead)
        var next = activeMilestones[agent.id] ?? [:]
        // Prune rows no longer in a notifiable state so recurring blockers can fire later.
        next = next.filter { current[$0.key] == $0.value }
        for (workID, identity) in current where !excluded.contains(workID) {
            next[workID] = identity
        }
        activeMilestones[agent.id] = next
    }

    mutating func forget(_ agentID: AgentID) {
        activeMilestones.removeValue(forKey: agentID)
    }

    /// Removes state for leads that no longer exist in `state`.
    mutating func prune(in state: ShepherdState) {
        let liveLeads = Set(state.agents.compactMap { $0.orchestrator == nil ? nil : $0.id })
        activeMilestones = activeMilestones.filter { liveLeads.contains($0.key) }
    }

    /// Decides whether a finished (non-failure) turn should notify.
    mutating func shouldNotifyFinishedTurn(agent: Agent, in state: ShepherdState,
                                         provenance: TurnProvenance) -> Bool {
        prune(in: state)
        if let lead = agent.orchestrator {
            return shouldNotifyLead(agent.id, lead: lead, provenance: provenance)
        }
        if Self.isOrchestratorWorker(agent, in: state) {
            return shouldNotifyWorker(agent, in: state, provenance: provenance)
        }
        return true
    }

    /// Consumes a newly confirmed merge for `leadID` (for delayed GitHub merge confirmation
    /// that arrives while peers are still active and no future lead turn runs). Returns true
    /// exactly once per confirmed merge identity.
    mutating func consumeConfirmedMerge(leadID: AgentID, work item: OrchestratorWork) -> Bool {
        guard let identity = Self.confirmedMergeIdentity(for: item) else { return false }
        var seen = activeMilestones[leadID] ?? [:]
        if seen[item.id] == identity { return false }
        seen[item.id] = identity
        activeMilestones[leadID] = seen
        return true
    }

    /// Consumes any newly confirmed merges on `agent`'s lead that have not yet been surfaced.
    /// Also prunes seen entries for cleared, trimmed, or resumed work rows.
    mutating func consumeConfirmedMerges(for agent: Agent) -> [OrchestratorWork] {
        guard let lead = agent.orchestrator else { return [] }
        let current = Self.notifiableMilestones(in: lead)
        var seen = (activeMilestones[agent.id] ?? [:]).filter { current[$0.key] == $0.value }
        var newlyMerged: [OrchestratorWork] = []
        for item in lead.work {
            guard let identity = Self.confirmedMergeIdentity(for: item) else { continue }
            if seen[item.id] != identity {
                seen[item.id] = identity
                newlyMerged.append(item)
            }
        }
        activeMilestones[agent.id] = seen
        return newlyMerged
    }

    private mutating func shouldNotifyLead(_ id: AgentID, lead: OrchestratorLead,
                                           provenance: TurnProvenance) -> Bool {
        let current = Self.notifiableMilestones(in: lead)
        let previous = (activeMilestones[id] ?? [:]).filter { current[$0.key] == $0.value }
        // Direct user chat or uncertain provenance is never suppressed.
        guard provenance == .internalOrchestrator else {
            let excluded = Self.undeliveredWorkIDs(in: lead)
            var next = previous
            for (workID, identity) in current where !excluded.contains(workID) {
                next[workID] = identity
            }
            activeMilestones[id] = next
            return true
        }
        let fresh = current.filter { previous[$0.key] != $0.value }
        activeMilestones[id] = current
        return !fresh.isEmpty
    }

    private func shouldNotifyWorker(_ agent: Agent, in state: ShepherdState,
                                    provenance: TurnProvenance) -> Bool {
        // Direct user chat or uncertain provenance is never suppressed.
        guard provenance == .internalOrchestrator else { return true }
        // Inbound Fleet workers report back to their remote lead.
        if agent.dispatchedFrom?.orchestratorWork != nil {
            return false
        }
        // Local workers stay quiet only while their owning lead exists and does not need the person on this row.
        guard let ownerID = agent.startedBy?.agentID,
              let lead = state.agents.first(where: { $0.id == ownerID })?.orchestrator,
              lead.work(of: agent.id) != nil else {
            return true
        }
        return lead.reportNeedsPerson(agent.id)
    }

    static func isOrchestratorWorker(_ agent: Agent, in state: ShepherdState) -> Bool {
        guard agent.orchestrator == nil else { return false }
        if agent.dispatchedFrom?.orchestratorWork != nil { return true }
        if agent.startedBy?.orchestratorWork != nil { return true }
        return state.agents.contains { $0.orchestrator?.work(of: agent.id) != nil }
    }

    /// Computes trusted provenance from host RPC thread state (server queue) and/or host-authenticated
    /// message metadata. Never inspects pasted text prefixes, message counts, or absent snapshots.
    static func provenance(for agent: Agent, in state: ShepherdState,
                           messages: [NativeThreadMessage]?,
                           lastInputFromPerson: Bool? = nil,
                           workerOpeningTurn: Bool = false) -> TurnProvenance {
        if lastInputFromPerson == true { return .personOrUncertain }
        if agent.orchestrator != nil {
            if lastInputFromPerson == false { return .internalOrchestrator }
            if let lastUser = messages?.last(where: { $0.role == "user" }),
               lastUser.workReportBatch != nil {
                return .internalOrchestrator
            }
            return .personOrUncertain
        }
        if isOrchestratorWorker(agent, in: state) {
            if workerOpeningTurn || lastInputFromPerson == false {
                return .internalOrchestrator
            }
            if let lastUser = messages?.last(where: { $0.role == "user" }),
               lastUser.agentMessage != nil {
                return .internalOrchestrator
            }
            return .personOrUncertain
        }
        return .personOrUncertain
    }

    static func undeliveredWorkIDs(in lead: OrchestratorLead) -> Set<Int> {
        Set(lead.updates.map(\.work)).union(lead.awaitingAttention.map(\.id))
    }

    static func confirmedMergeIdentity(for item: OrchestratorWork) -> MilestoneIdentity? {
        guard item.state == .merged, let pull = item.pullRequest, pull.merged else { return nil }
        return MilestoneIdentity(state: .merged, discriminator: "\(pull.number):\(pull.head ?? "")")
    }

    /// Shipped outcomes and actionable blockers only:
    /// - Confirmed merged change (`state == .merged && pullRequest?.merged == true`)
    /// - Final research completion (`kind == .research && state == .done && !lead.isBusy`)
    /// - Actionable blockers (`state == .needsYou || state == .failed`)
    /// Never includes unmerged `.done` changes, intermediate research while active work runs,
    /// review `.done` rows, or idle `.inReview` rows.
    static func notifiableMilestones(in lead: OrchestratorLead) -> [Int: MilestoneIdentity] {
        var result: [Int: MilestoneIdentity] = [:]
        let busy = lead.isBusy
        for item in lead.work {
            if let merged = confirmedMergeIdentity(for: item) {
                result[item.id] = merged
            } else if item.kind == .research, item.state == .done, !busy {
                result[item.id] = MilestoneIdentity(state: .done, discriminator: "research")
            } else if item.state == .needsYou || item.state == .failed {
                result[item.id] = MilestoneIdentity(state: item.state, discriminator: item.detail)
            }
        }
        return result
    }
}
