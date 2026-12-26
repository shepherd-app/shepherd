import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// One process attempt, not the lifetime of an agent. Consume updates from one task.
/// Cancelling observation doesn't stop an interactive thread. A retry has its own session ID.
public struct AgentStartupReceipt: Sendable {
    public enum Status: Equatable, Sendable {
        case pending
        case needsInput
        case ready
        case working
        case failed(String)
        case cancelled
    }

    public let agentID: AgentID
    public let sessionID: SessionID
    public let openingID: UUID?
    public let updates: AsyncStream<Status>
    public let isRetry: Bool
}

/// Passed through both spawn paths, before the session starts reading the child's pipes.
struct AgentStartup: Sendable {
    let opening: OpeningPrompt?
    let events: AsyncStream<AgentStartupReceipt.Status>.Continuation
    var timeout: TimeInterval = 60
    /// The old session still owns this prompt until the new pane binding commits.
    var transferredOpeningID: UUID?
}

extension RPCThreadState {
    /// Owned by this session's queue. A new process can never complete the previous
    /// attempt, even though Retry uses the same agent and opening operation IDs.
    final class Startup {
        let openingID: UUID?
        private let events: AsyncStream<AgentStartupReceipt.Status>.Continuation
        private let timeout: TimeInterval
        private var deadline = UUID()
        private var waiting = false
        private var served = false
        private weak var thread: RPCThreadState?

        init(_ launch: AgentStartup, thread: RPCThreadState) {
            openingID = launch.opening?.operationID ?? launch.transferredOpeningID
            events = launch.events
            timeout = launch.timeout
            self.thread = thread
            events.yield(.pending)
            arm()
        }

        func dialogsChanged(_ dialogs: [NativeThreadDialog]) {
            let human = dialogs.contains { $0.unavailable == nil }
            guard human != waiting else { return }
            waiting = human
            deadline = UUID()
            if human {
                events.yield(.needsInput)
            } else {
                events.yield(.pending)
                if served && openingID == nil { finish(.ready) } else { arm() }
            }
        }

        func progressed() {
            if !waiting && !served { arm() }
        }

        func ready() {
            served = true
            guard !waiting else { return }
            if openingID == nil { finish(.ready) } else { arm() }
        }

        func consumed(_ operation: UUID?) {
            guard served, let openingID, openingID == operation else { return }
            finish(.working)
        }

        func refused(_ operation: UUID, reason: String) {
            guard operation == openingID else { return }
            finish(.failed(reason))
        }

        func finish(_ status: AgentStartupReceipt.Status) {
            guard let thread, thread.startup === self else { return }
            thread.startup = nil
            thread.onStartupEnded?(status)
            events.yield(status)
            events.finish()
        }

        private func arm() {
            deadline = UUID()
            let token = deadline
            thread?.queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self, self.deadline == token, let thread = self.thread,
                      thread.startup === self else { return }
                thread.onStartupExpired?()
                self.finish(.failed(self.served ? "Opening message did not start a turn in time. Delivery is uncertain."
                                                : "The harness did not finish starting in time."))
                // Fence late replies. Only unread prompts, never an uncertain delivery,
                // are handed to Retry by SessionServer.sessionDidExit.
                thread.expireStartup()
            }
        }
    }
}
