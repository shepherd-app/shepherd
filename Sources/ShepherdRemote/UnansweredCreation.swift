import CryptoKit
import Foundation
import os
import ShepherdCore
import ShepherdProtocol

extension RemoteHostClientError {
    /// The host may have done what was asked: its answer was lost, or the creation is still
    /// provisional on the host (`native_starting`), not a final refusal.
    public var leavesOutcomeUnknown: Bool {
        switch self {
        case .disconnected, .timeout, .outcomeUnknown, .system: true
        case .rejected(let code, _) where code == NativeThreadCode.starting: true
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

/// Per submission, captured after image preparation. The host scopes receipts to the
/// authenticated creator. A legacy snapshot without a receipt cannot prove delivery.
public final class CreationProof: Sendable {
    private let expected = OSAllocatedUnfairLock<Data?>(initialState: nil)
    private let existing: Agent?

    public init(existing: Agent? = nil) { self.existing = existing }

    /// A row already in the snapshot cannot be an early push for this submission.
    public var awaitsNewRow: Bool { existing == nil }

    /// Only the transport sequence number varies between identical requests.
    public static func digest(_ request: RemoteRequest) -> Data? {
        let canonical: RemoteRequest
        switch request {
        case .orchestrators(_, .start(let start)):
            canonical = .orchestrators(id: 0, request: .start(start))
        case .startThread(_, let thread):
            canonical = .startThread(id: 0, thread: thread)
        case let .createAgent(_, space, cwd, model, thinking, prompt, branch, base, fetch, images, tier, chosen, picked):
            canonical = .createAgent(id: 0, spaceID: space, cwd: cwd, model: model, thinking: thinking,
                                     initialPrompt: prompt, worktreeBranch: branch, worktreeBase: base,
                                     worktreeFetchFirst: fetch, initialImages: images, serviceTier: tier,
                                     agentID: chosen, thinkingPicked: picked)
        default: return nil
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let bytes = try? encoder.encode(canonical) else { return nil }
        return Data(SHA256.hash(data: bytes))
    }

    public func record(_ request: RemoteRequest) throws {
        // Older hosts may acknowledge any taken id. Never send a known collision to one.
        guard let digest = Self.digest(request), existing.map({ agent in
            guard let receipt = agent.creationReceipt else { return false }
            return agent.spaceID == receipt.spaceID && receipt.digest == digest
        }) ?? true else {
            throw RemoteHostClientError.rejected(code: "invalid", message: "Could not verify this thread creation.")
        }
        expected.withLock { $0 = digest }
    }

    public func matches(_ agent: Agent) -> Bool {
        guard let receipt = agent.creationReceipt, receipt.spaceID == agent.spaceID else { return false }
        return expected.withLock { $0 == receipt.digest }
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
        case unverified

        public init(_ agentID: AgentID, in state: ShepherdState, proof: CreationProof) {
            guard let agent = state.agents.first(where: { $0.id == agentID }) else {
                self = .absent
                return
            }
            guard proof.matches(agent) else { self = .unverified; return }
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
            case .unverified: return false
            case .hostGone: return false
            case .absent:
                if seen { return false }
                absent += interval
                if absent >= absentLimit { return false }
            case .starting:
                seen = true
                starting += interval
                if starting >= startingLimit { return false }
            case .away(let counts):
                if counts { away += interval }
                if away >= awayLimit { return false }
            }
            do { try await pause(interval) } catch { return false }
        }
    }
}

/// One draft's creation id across taps: the host treats the chosen id as the creation's
/// idempotency key, so retrying the same draft after a lost reply lands on the thread the
/// first attempt made instead of duplicating it. A changed draft (or host) mints a new id.
/// A refusal is final even on later taps. Only a lost reply may be reconciled against a receipt.
public struct CreationAttemptIDs: Sendable {
    private var last: (host: UUID, creation: NewThreadCreation, images: [NativeImage], id: AgentID, taps: Int)?
    public init() {}

    public mutating func id(for creation: NewThreadCreation, images: [NativeImage], host: UUID) -> (AgentID, taps: Int) {
        if let last, last.host == host, last.creation == creation, last.images == images {
            self.last = (host, creation, images, last.id, last.taps + 1)
            return (last.id, last.taps + 1)
        }
        let id = AgentID()
        last = (host, creation, images, id, 1)
        return (id, 1)
    }

    public mutating func opened() { last = nil }
}
