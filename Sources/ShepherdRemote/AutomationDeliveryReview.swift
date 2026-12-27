import Foundation
import ShepherdCore
import ShepherdProtocol

public extension AutomationRun {
    var requiresDeliveryReview: Bool {
        startup?.delivery == .uncertain && [.failed, .stopped, .interrupted].contains(result)
    }

    func verifyingThread(_ agents: Set<AgentID>) -> Self {
        guard let agentID, !agents.contains(agentID) else { return self }
        var copy = self
        copy.agentID = nil
        return copy
    }
}

public extension LoopStepRecord {
    var requiresDeliveryReview: Bool {
        startup?.delivery == .uncertain && [.failed, .stopped, .interrupted].contains(state)
    }
}

/// One person's decision covers just this host, configuration, action and
/// evidence. Rebuild at confirmation; never turn a moved target into a retry.
public struct AutomationDeliveryReview: Equatable, Identifiable, Sendable {
    public let key: AutomationKey
    public let request: RemoteAutomationRequest
    public let scope: AutomationDeliveryScope
    public var guardedRequest: RemoteAutomationRequest { .reviewed(scope) }

    public var id: AutomationKey { key }
    public var required: Bool { !scope.uncertainRuns.isEmpty || scope.cycles.contains { !$0.uncertainSteps.isEmpty } }
    public var title: String { "Start “\(scope.automation.name)” again?" }
    public var message: String {
        "Delivery is uncertain. Earlier work may already have started. Check the original threads before starting again to avoid duplicate work."
    }
    public static let changed = "The loop or its delivery history changed. Review it before starting again."

    public init?(key: AutomationKey, request: RemoteAutomationRequest, automation: Automation?,
                 runs: [AutomationRun]?, record: LoopRecord?) {
        guard let automation, automation.id == key.automation, let runs,
              !automation.isGoalLoop || record != nil else { return nil }
        self.key = key
        self.request = request
        guard let current = AutomationDeliveryScope(request: request, automation: automation, runs: runs, cycles: record?.cycles ?? []) else { return nil }
        scope = current
    }
}

public extension AutomationDeliveryScope {
    static var cycleLimit: Int { 20 }

    init?(request: RemoteAutomationRequest, automation: Automation, runs: [AutomationRun], cycles history: [LoopCycle]) {
        let action: AutomationDeliveryScope.Action
        var relevant = runs
        var cycles = automation.isGoalLoop ? Array(history.suffix(Self.cycleLimit)) : []
        var target: LoopStep?
        switch request {
        case .retryStep(let id, let revision, let step):
            guard let latest = cycles.last, latest.id == id, latest.revision == revision else { return nil }
            action = .retry(id, revision, step)
            relevant = runs.filter { $0.cycleID == id && $0.step == step }
            cycles = [latest]
            target = step
        case .run: action = .run
        case .runEvent(let id): action = .event(id)
        default: return nil
        }
        self.init(action: action, automation: automation, runs: relevant.map(\.id),
                                        uncertainRuns: relevant.filter(\.requiresDeliveryReview).map(\.id),
                                        cycles: cycles.map { cycle in
            let indices = cycle.steps.indices.filter { i in
                (target == nil || target == cycle.steps[i].step) && cycle.steps[i].requiresDeliveryReview
            }
            return .init(id: cycle.id, revision: cycle.revision, uncertainSteps: indices)
        })
    }
}

public extension LoopRecord {
    /// The cycle log outlives deleted threads. Keep the attempt, not a dead link.
    func verifyingThreads(_ agents: Set<AgentID>) -> Self {
        var copy = self
        for i in cycles.indices {
            for j in cycles[i].steps.indices {
                if let id = cycles[i].steps[j].agentID, !agents.contains(id) {
                    copy.cycles[i].steps[j].agentID = nil
                }
            }
        }
        return copy
    }
}
