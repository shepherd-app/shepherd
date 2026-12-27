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
    private let automation: Automation
    private let runs: [AutomationRun]
    private let cycle: LoopCycle?
    private let attempts: [LoopStepRecord]

    public var id: AutomationKey { key }
    public var required: Bool { !runs.isEmpty || !attempts.isEmpty }
    public var title: String { "Start “\(automation.name)” again?" }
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
        self.automation = automation
        cycle = record?.latest
        let uncertain = runs.filter(\.requiresDeliveryReview)
        switch request {
        case .retryStep(let id, let revision, let step):
            guard let latest = record?.latest, latest.id == id, latest.revision == revision else { return nil }
            self.runs = uncertain.filter { $0.cycleID == id && $0.step == step }
            attempts = latest.steps.filter { $0.step == step && $0.requiresDeliveryReview }
        case .run, .runEvent:
            self.runs = uncertain
            attempts = (record?.cycles ?? []).flatMap(\.steps).filter(\.requiresDeliveryReview)
        default: return nil
        }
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
