import Foundation
import ShepherdCore

extension RemoteHostClientError {
    /// The host may have done what was asked: its answer was lost, not a refusal.
    public var leavesOutcomeUnknown: Bool {
        switch self {
        case .disconnected, .timeout, .outcomeUnknown, .system: true
        case .resolveFailed, .rejected: false
        }
    }

    /// The connection the request went on is gone, so only a later one's state says what the host did.
    public var endedConnection: Bool {
        switch self {
        case .disconnected, .system: true
        case .resolveFailed, .timeout, .outcomeUnknown, .rejected: false
        }
    }
}

/// A new thread whose `createAgent` was never answered. The host goes on with the start, so its state, not the lost request, says
/// whether the thread failed.
public enum UnansweredCreation {
    /// What a client can tell of the thread now.
    public enum Sight: Equatable, Sendable {
        /// The host is gone from this client, or refuses it for good.
        case hostGone
        /// Not connected, or the state at hand is from before the drop. `counts` is false while the app is in the background.
        case away(counts: Bool)
        /// Not listed. Until it has been seen this can also be a host that has not added it yet: it checks the request and saves first.
        case absent
        /// Listed, with no session yet: its checkout can still fail, which removes it.
        case starting
        case running

        public init(_ agentID: AgentID, in state: ShepherdState) {
            guard let agent = state.agents.first(where: { $0.id == agentID }) else {
                self = .absent
                return
            }
            let leaves = state.tabs.first { $0.id == agent.tabID }?.layout.leaves ?? []
            let pane = leaves.first { agent.paneID == nil || $0.id == agent.paneID }
            self = pane?.sessionID == nil ? .starting : .running
        }
    }

    /// Looks until the host has said. True when the thread is there; false to treat the start as failed. The limits are counted in
    /// looks, so time in which the app is suspended is not spent.
    @MainActor
    public static func landed(
        interval: Duration = .milliseconds(200),
        absentLimit: Duration = .seconds(3),
        awayLimit: Duration = .seconds(120),
        startingLimit: Duration = .seconds(700),
        pause: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        look: @MainActor () -> Sight
    ) async -> Bool {
        var absent = Duration.zero, away = Duration.zero, starting = Duration.zero
        var seen = false
        while true {
            switch look() {
            case .running: return true
            case .hostGone: return seen
            case .absent:
                if seen { return false }
                absent += interval
                if absent >= absentLimit { return false }
            case .starting:
                seen = true
                starting += interval
                if starting >= startingLimit { return true }
            case .away(let counts):
                if counts { away += interval }
                if away >= awayLimit { return seen }
            }
            do { try await pause(interval) } catch { return seen }
        }
    }
}
