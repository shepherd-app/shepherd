import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

struct AutomationStopFence: Equatable, Sendable, Codable {
    var automationID: AutomationID
    var generation: UInt64
}

/// Reviewed Goal loop step evidence carried across waitingSteps, metric reads,
/// worktree provisioning, Fleet placement, and harness bootstrap.
struct StepDeliveryGuard: Equatable, Codable, Sendable {
    var automation: Automation
    var runs: [UUID]
    var uncertainRuns: [UUID]
    /// Other cycles (for startCycle) or the single retried cycle's pre-retry uncertain step indices.
    var otherCycles: [AutomationDeliveryScope.Cycle]
    var uncertainStepIndices: [Int]
    var cycleID: UUID
    var step: LoopStep
    var suggestionID: String?
    var agentID: AgentID
    var isRetry: Bool
}

extension SessionServer {
    /// Server queue only. Never use the client's automation as launch input.
    /// Legacy controls can act only when there is no uncertainty to acknowledge.
    func checkDelivery(_ id: AutomationID, request: RemoteAutomationRequest, scope: AutomationDeliveryScope?,
                       excluding opening: AgentID? = nil, operation: UUID? = nil) throws {
        guard var automation = store.state.automations.first(where: { $0.id == id }), automation.projectID == nil,
              runLog.recheck() == nil else { throw AgentStartFailure(message: AutomationDeliveryReview.changed) }
        let history = runLog.runs(for: id, in: store.state)
        // A manual run links its fresh agent while bootstrap is still waiting.
        if let opening, automation.agentID == opening { automation.agentID = scope?.automation.agentID }
        let runs = history.filter { (opening == nil || $0.agentID != opening) && (operation == nil || $0.deliveryID != operation) }
        var expected = scope
        // Registering a triggered thread rotates a full history by exactly
        // one. Never excuse rotation by a different thread.
        if let scope, (opening != nil && history.last?.agentID == opening) || (operation != nil && history.last?.deliveryID == operation),
           scope.runs.count == AutomationRunLog.limit, runs.count == scope.runs.count - 1 {
            expected = AutomationDeliveryScope(action: scope.action, automation: scope.automation,
                                               runs: Array(scope.runs.dropFirst()),
                                               uncertainRuns: scope.uncertainRuns.filter { $0 != scope.runs.first },
                                               cycles: scope.cycles)
        }
        let cycles = automation.isGoalLoop ? try loopStore.cycles(id) : []
        guard let current = AutomationDeliveryScope(request: request, automation: automation, runs: runs, cycles: cycles),
              expected.map({ $0 == current }) ?? (current.uncertainRuns.isEmpty && current.cycles.allSatisfy { $0.uncertainSteps.isEmpty })
        else { throw AgentStartFailure(message: AutomationDeliveryReview.changed) }
    }

    func checkDelivery(_ scope: AutomationDeliveryScope, excluding opening: AgentID? = nil) throws {
        try checkDelivery(scope.automation.id, request: scope.request, scope: scope, excluding: opening)
    }

    /// Server queue: verifies a reviewed Goal loop step against the exact host definition,
    /// run history, and cycle uncertainty state right up to opening dispatch or Fleet placement.
    func checkStepDelivery(_ guardState: StepDeliveryGuard) throws {
        let id = guardState.automation.id
        guard loopStepStillWanted(id, cycleID: guardState.cycleID, agentID: guardState.agentID) else {
            throw AgentStartFailure(message: "the step was stopped")
        }
        guard let automation = store.state.automations.first(where: { $0.id == id }),
              automation.projectID == nil, automation == guardState.automation,
              runLog.recheck() == nil else {
            throw AgentStartFailure(message: AutomationDeliveryReview.changed)
        }
        let history = runLog.runs(for: id, in: store.state)
        let filteredHistory = history.filter { $0.agentID != guardState.agentID }
        let relevant = guardState.isRetry
            ? filteredHistory.filter { $0.cycleID == guardState.cycleID && $0.step == guardState.step }
            : filteredHistory
        var expectedRuns = guardState.runs
        var expectedUncertain = guardState.uncertainRuns
        if !guardState.isRetry, history.last?.agentID == guardState.agentID,
           expectedRuns.count == AutomationRunLog.limit, relevant.count == expectedRuns.count - 1 {
            let dropped = expectedRuns.removeFirst()
            expectedUncertain.removeAll { $0 == dropped }
        }
        guard relevant.map(\.id) == expectedRuns,
              relevant.filter(\.requiresDeliveryReview).map(\.id) == expectedUncertain else {
            throw AgentStartFailure(message: AutomationDeliveryReview.changed)
        }
        let cycles = try loopStore.cycles(id)
        let windowed = Array(cycles.suffix(AutomationDeliveryScope.cycleLimit))
        guard let target = windowed.last, target.id == guardState.cycleID else {
            throw AgentStartFailure(message: AutomationDeliveryReview.changed)
        }
        // Reject if another attempt for the same step/suggestion started after ours.
        guard let ownIndex = target.steps.lastIndex(where: { $0.agentID == guardState.agentID }),
              !target.steps[(ownIndex + 1)...].contains(where: { $0.step == guardState.step && $0.suggestionID == guardState.suggestionID }) else {
            throw AgentStartFailure(message: AutomationDeliveryReview.changed)
        }
        let uncertainIndices = target.steps.indices.filter { i in
            target.steps[i].agentID != guardState.agentID
                && (!guardState.isRetry || target.steps[i].step == guardState.step)
                && target.steps[i].requiresDeliveryReview
        }
        guard uncertainIndices == guardState.uncertainStepIndices else {
            throw AgentStartFailure(message: AutomationDeliveryReview.changed)
        }
        if !guardState.isRetry {
            let others = windowed.filter { $0.id != guardState.cycleID }.map { cycle in
                AutomationDeliveryScope.Cycle(
                    id: cycle.id, revision: cycle.revision,
                    uncertainSteps: cycle.steps.indices.filter { cycle.steps[$0].requiresDeliveryReview }
                )
            }
            let expectedOthers = guardState.otherCycles.count == AutomationDeliveryScope.cycleLimit
                && others.count == guardState.otherCycles.count - 1
                ? Array(guardState.otherCycles.dropFirst())
                : guardState.otherCycles
            guard others == expectedOthers else {
                throw AgentStartFailure(message: AutomationDeliveryReview.changed)
            }
        }
    }

    /// Server queue: verifies Stop or deletion has not superseded this automation start.
    func checkStopFence(_ fence: AutomationStopFence) throws {
        guard automationStopGeneration[fence.automationID, default: 0] == fence.generation,
              store.state.automations.contains(where: { $0.id == fence.automationID }) else {
            throw AgentStartFailure(message: "the loop was stopped")
        }
    }

    /// Server queue: checked at admission and immediately before stdin dispatch for an existing-thread
    /// automation delivery. Rejects duplicate, withdrawn, deleted, stopped, or stale-consent deliveries.
    func permitsAutomationDelivery(_ operation: UUID, agentID: AgentID) -> Bool {
        guard runLog.isPendingDelivery(operation, agentID: agentID),
              let automationID = runLog.automationOwningDelivery(operation),
              store.state.automations.contains(where: { $0.id == automationID }) else {
            automationDeliveryScopes.removeValue(forKey: operation)
            return false
        }
        if let scope = automationDeliveryScopes[operation] {
            guard (try? checkDelivery(scope.automation.id, request: scope.request, scope: scope, operation: operation)) != nil else {
                return false
            }
        }
        return true
    }
}
