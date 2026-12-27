import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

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
}
