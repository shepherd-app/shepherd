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
        /// The harness handled a command/input without starting a model turn.
        case handled
        case failed(String)
        case cancelled
    }

    public let agentID: AgentID
    public let sessionID: SessionID
    public let openingID: UUID?
    public let updates: AsyncStream<Status>
    public let isRetry: Bool
    /// Retry may transfer the opening, never widen the authority it was admitted under.
    var fence: LaunchFence?
}

/// Passed through both spawn paths, before the session starts reading the child's pipes.
struct AgentStartup: Sendable {
    let opening: OpeningPrompt?
    var review: ReviewDispatch?
    var workerOwner: AgentID?
    let events: AsyncStream<AgentStartupReceipt.Status>.Continuation
    var timeout: TimeInterval = 60
    var waitsForBinding = false
    var withdrawFailedOpening = false
    /// Checked on the owning queue immediately before a reviewed prompt goes out.
    var permitsOpening: (@Sendable () -> Bool)?
    /// The old session still owns this prompt until the new pane binding commits.
    var retry: Retry?
    static let routeMismatch = "The harness did not confirm the selected model and thinking level."

    struct Retry: Sendable {
        let held: HeldOpening
        let agent: Agent
        let model: String?

        var resumedSession: String?
        var resumedThinking: String?

        func matches(model: String?, thinking: String?, session: String?) -> Bool {
            if let resumedSession, session != resumedSession { return false }
            if let expected = self.model {
                guard model == expected else { return false }
            } else {
                guard resumedSession != nil, model?.isEmpty == false else { return false }
            }
            let level = agent.thinkingLevel?.rawValue ?? resumedThinking
            return level == nil || thinking == level
        }
    }
}

extension RPCThreadState {
    /// Owned by this session's queue. A new process can never complete the previous
    /// attempt, even though Retry uses the same agent and opening operation IDs.
    final class Startup {
        let retry: AgentStartup.Retry?
        let openingID: UUID?
        let workerOpening: (owner: AgentID, text: String)?
        private let events: AsyncStream<AgentStartupReceipt.Status>.Continuation
        private let timeout: TimeInterval
        private let withdrawFailedOpening: Bool
        private let permitsOpening: (@Sendable () -> Bool)?
        private let startingTurnSequence: Int
        private var deadline = UUID()
        private var waiting = false
        private var served = false
        private var command: String?
        private weak var thread: RPCThreadState?

        init(_ launch: AgentStartup, thread: RPCThreadState) {
            workerOpening = launch.workerOwner.flatMap { owner in launch.opening.map { (owner, $0.text) } }
            retry = launch.retry
            openingID = launch.opening?.operationID ?? launch.retry?.held.operationID
            events = launch.events
            timeout = launch.timeout
            withdrawFailedOpening = launch.withdrawFailedOpening
            permitsOpening = launch.permitsOpening
            startingTurnSequence = thread.turnSequence
            self.thread = thread
            events.yield(.pending)
            arm()
        }

        // An empty reviewed set retains its operation ID for the pane binding
        // check, but no opening will be dispatched to acknowledge a turn.
        private var awaitsOpening: Bool {
            openingID != nil && retry?.held.operations?.isEmpty != true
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
                if served && !awaitsOpening { finish(.ready) } else { arm() }
            }
        }

        func progressed() {
            if !waiting && !served { arm() }
        }

        func ready() {
            served = true
            guard !waiting else { return }
            if !awaitsOpening { finish(.ready) } else { arm() }
        }

        func permits(_ operation: UUID) -> Bool {
            operation != openingID || permitsOpening?() != false
        }

        func dispatching(_ operation: UUID, prompt: String) {
            guard operation == openingID, prompt.hasPrefix("/") else { return }
            command = String(prompt.dropFirst().prefix { !$0.isWhitespace })
        }

        func commandFailed(_ name: String, reason: String) {
            if name == command { finish(.failed(reason)) }
        }

        /// The reply belongs to the RPC request, even if an input handler rewrites
        /// the entire user message. A generic success or queue acknowledgement
        /// alone isn't proof that this particular turn started.
        func accepted(_ operation: UUID, disposition: String?) {
            guard served, operation == openingID else { return }
            switch disposition {
            case "started": finish(.working)
            case "handled": finish(.handled)
            default: break
            }
        }

        func retired(_ operation: UUID) {
            guard operation == openingID else { return }
            if command != nil { finish(.handled) }
            else if let thread, thread.turnSequence > startingTurnSequence { finish(.working) }
            else { finish(.failed("The harness accepted the opening message but did not confirm a turn.")) }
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
            // Make the withdrawal atomic with failure or cancellation. A queue
            // resume or bootstrap completion can race the receipt observer; only
            // the originating unattended message is ours.
            if withdrawFailedOpening, let openingID {
                switch status {
                case .failed, .cancelled:
                    thread.withdrawOpeningPrompt(id: openingID)
                default: break
                }
            }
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
                if !self.served { thread.onStartupExpired?() }
                self.finish(.failed(self.served ? "Opening message did not start a turn in time. Delivery is uncertain."
                                                : "The harness did not finish starting in time."))
                // A silent boot never served. Once served, missing correlation is
                // *not* proof the engine is dead: never interrupt or replay a turn.
                if !self.served { thread.expireStartup() }
            }
        }
    }
}
