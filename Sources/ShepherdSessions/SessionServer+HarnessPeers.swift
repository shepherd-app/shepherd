import Foundation
import ShepherdCore
import ShepherdProtocol

/// Another thread's live request (agent_read, agent_steer, agent_interrupt, agent_wait's status) for a target whose harness has
/// no extension to answer them (Kestrel; a harness reached over MCP): the host answers from the thread it already serves, as
/// pi's panes extension answers from its session (`shepherd-panes.ts`), with its words and limits. Another thread's message to
/// such a thread reaches it through the host's socket for it (`ShepherdHostTools`): a report becomes a host message the model
/// reads without a turn (`RPCCommand.customMessage`, `deliverAs: .context`), a task a queued prompt.
extension SessionServer {
    /// Server queue. Whether `agentID` runs on a harness whose live requests the host answers itself.
    func answersForHarness(_ agentID: AgentID) -> Bool {
        guard let agent = store.state.agents.first(where: { $0.id == agentID }), !agent.runsOnPi,
              let thread = rpcThread(forAgent: agentID) else { return false }
        return thread.session.isAlive
    }

    /// Server queue. The answer to `request` for a harness thread: its history as the harness reported it, a steer into its
    /// queue (a run reads it at its next step; an idle thread starts with it, as pi's `sendUserMessage` does), a stop that
    /// keeps what is queued, and whether it is idle. `done` runs on the server queue.
    func answerHarnessCoordination(targetAgentID: AgentID, request: AgentCoordinationRequest,
                                   agentMessage: NativeAgentMessage? = nil,
                                   done: @escaping (AgentCoordinationResult) -> Void) {
        func failed(_ message: String) -> AgentCoordinationResult { .init(text: String(("Error: " + message).prefix(1000)), code: "recipient_error") }
        guard let thread = rpcThread(forAgent: targetAgentID), thread.isServable, thread.session.isAlive else {
            done(failed("live session context unavailable"))
            return
        }
        switch request.operation {
        case .read:
            guard let text = Self.hostedRead(thread.history, after: request.after, limit: request.limit) else {
                done(failed("cursor is not on the current branch; read again without after"))
                return
            }
            done(.init(text: text, sessionID: thread.piSessionID))
        case .steer:
            guard let text = request.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                done(failed("steering text is required"))
                return
            }
            thread.lastInputFromPerson = false
            thread.send(id: UUID(), text: text, delivery: thread.running ? .steer : .followUp, images: [],
                        alone: true, agentMessage: agentMessage, fromPerson: false, explicitPeerSteer: true) { result in
                if case .failure(_, let message) = result { done(failed(message)); return }
                done(.init(text: "steering dispatch requested; acceptance and consumption are not confirmed"))
            }
        case .interrupt:
            thread.abortRunKeepingQueue {}
            done(.init(text: "current-turn cancellation requested, not confirmed stopped; tools must cooperate. A pending retry or compaction is cancelled too; queued messages stay queued."))
        case .status:
            done(.init(text: "live activity snapshot", idle: !thread.piBusy && thread.items.isEmpty, sessionID: thread.piSessionID,
                       connectionID: thread.session.id.rawValue))
        case .delete:
            done(failed("unsupported live agent operation"))
        }
    }

    /// `agent_read` of a thread's history, as the panes extension reads pi's branch: the finalized visible messages (a
    /// person's, the agent's, tool results, a shown custom message and a compaction's summary), their text only, each cut
    /// to 4000 characters and all to 48 KiB, the latest `limit` (20, at most 100) or the next after the entry `after`.
    /// Nil when `after` names no entry of it.
    static func hostedRead(_ history: [NativeThreadMessage], after: String?, limit: Int?) -> String? {
        var start = 0
        if let after {
            guard let index = history.firstIndex(where: { $0.entryID == after }) else { return nil }
            start = index + 1
        }
        let roles: Set<String> = ["user", "assistant", "toolResult", "bashExecution", "custom"]
        let visible = history[start...].filter { $0.compaction != nil || roles.contains($0.role) }
        let count = max(1, min(100, limit ?? 20))
        let selected = after == nil ? Array(visible.suffix(count)) : Array(visible.prefix(count))
        var rows: [[String: Any]] = []
        var bytes = 0
        for message in selected {
            let body = message.compaction.map { $0.summary ?? "" }
                ?? message.blocks.filter { $0.kind == .text }.map(\.text).joined(separator: "\n")
            let text = ShepherdTools.jsSlice(body, 4000)
            let row: [String: Any] = ["id": message.entryID, "role": message.compaction == nil ? message.role : "compaction",
                                      "text": text, "truncated": text.utf16.count < body.utf16.count]
            let size = (try? JSONSerialization.data(withJSONObject: row).count) ?? 0
            if bytes + size > 48 * 1024 { break }
            rows.append(row)
            bytes += size
        }
        let page: [String: Any] = [
            "messages": rows, "nextCursor": (rows.last?["id"] as? String ?? after).map { $0 as Any } ?? NSNull(),
            "hasMore": rows.count < selected.count || (after != nil && visible.count > rows.count),
            "omittedEarlier": after == nil && visible.count > selected.count,
        ]
        return (try? JSONSerialization.data(withJSONObject: page, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}
