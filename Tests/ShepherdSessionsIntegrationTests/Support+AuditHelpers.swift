import Foundation
import Testing
import ShepherdTestSupport
@testable import ShepherdCore
@testable import ShepherdProtocol
@testable import ShepherdRemote
@testable import ShepherdSessions

extension ScratchServer {
    /// Holds `agent`'s capture queue until the returned semaphore is signalled.
    func holdCapture(_ agent: AgentID) async -> DispatchSemaphore {
        let release = DispatchSemaphore(value: 0)
        await withCheckedContinuation { continuation in
            server.changes.captureQueue(agent).async { continuation.resume(); release.wait() }
        }
        return release
    }
}

extension AutomationHosting {
    /// Starts each thread only as far as its record, kept in `started`, then throws `error`: nothing is launched.
    @MainActor static func failingBeforeLaunch(on server: SessionServer, started: Locked<[Agent]>, _ error: any Error,
                                               thinking: ThinkingLevel = .off) -> AutomationHosting {
        AutomationHosting(
            defaults: { .init(model: "stub/model-a", thinking: thinking, serviceTier: .standard, worktreeFetchBeforeCreate: false, projectsEnabled: false) },
            startAgent: { config in
                try await server.startNewAgentWithReceipt(config, launch: AgentLaunchSettings(), defaultServiceTier: .standard, prepare: { id in
                    let agent = try #require(server.state.agents.first { $0.id == id })
                    started.withValue { $0.append(agent) }
                    throw error
                })
            },
            deleteAgent: { _ in }, stopRun: { _ in })
    }
}

extension NativeThreadResult {
    var wasAccepted: Bool { if case .accepted = self { true } else { false } }
}
