import Foundation
import ShepherdCore
import ShepherdProtocol

/// Another thread's live request (agent_read, agent_steer, agent_interrupt, agent_wait) and context-only report, for a target
/// whose harness has no extension to answer them (Kestrel; a harness reached over MCP): the host answers from the thread it
/// already serves, as pi's panes extension answers from its session. Words and limits are the extension's.
extension SessionServer {
    /// Server queue. Whether `agentID` is served here rather than by its own connection.
    func answersForHarness(_ agentID: AgentID) -> Bool {
        guard let agent = store.state.agents.first(where: { $0.id == agentID }), !agent.runsOnPi else { return false }
        return rpcThread(forAgent: agentID) != nil
    }

    /// Server queue. The answer to `request` for a harness thread, or nil when it is answered later (`done`).
    func answerHarnessCoordination(targetAgentID: AgentID, request: AgentCoordinationRequest,
                                   done: @escaping (AgentCoordinationResult) -> Void) {
        guard let thread = rpcThread(forAgent: targetAgentID), thread.isServable, thread.session.isAlive else {
            done(.init(text: "Error: live session context unavailable", code: "recipient_error"))
            return
        }
        let sessionID = thread.piSessionID ?? ""
        switch request.operation {
        case .read:
            done(Self.harnessRead(thread.history, request: request, sessionID: sessionID))
        case .steer:
            guard let text = request.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                done(.init(text: "Error: steering text is required", code: "recipient_error"))
                return
            }
            thread.lastInputFromPerson = false
            // A running thread reads it at its next step; an idle one starts with it, as pi's sendUserMessage does.
            thread.send(id: UUID(), text: text, delivery: thread.running ? .steer : .followUp, images: [], alone: true) { result in
                if case .failure(_, let message) = result {
                    done(.init(text: "Error: \(message)", code: "recipient_error"))
                } else {
                    done(.init(text: "steering dispatch requested; acceptance and consumption are not confirmed"))
                }
            }
        case .interrupt:
            thread.stop { _ in }
            done(.init(text: "current-turn cancellation requested, not confirmed stopped; tools must cooperate. A pending retry or compaction is cancelled too; queued messages stay queued."))
        case .status:
            done(.init(text: "live activity snapshot", idle: !thread.piBusy && thread.items.isEmpty, sessionID: sessionID,
                       connectionID: thread.session.id.rawValue))
        case .delete:
            done(.init(text: "unsupported live agent operation", code: "recipient_error"))
        }
    }

    /// What agent_read returns: the latest `limit` (20) finalized visible messages, or the next after a cursor, each at most
    /// 4000 characters of text, 48 KiB in all.
    static func harnessRead(_ history: [NativeThreadMessage], request: AgentCoordinationRequest, sessionID: String) -> AgentCoordinationResult {
        let visible = history.filter { ["user", "assistant", "toolResult", "bashExecution", "compactionSummary"].contains($0.role) }
        var start = 0
        if let after = request.after {
            guard let index = visible.firstIndex(where: { $0.entryID == after }) else {
                return .init(text: "Error: cursor is not on the current branch; read again without after", code: "recipient_error")
            }
            start = index + 1
        }
        let limit = max(1, min(100, request.limit ?? 20))
        let rest = Array(visible[start...])
        let selected = request.after == nil ? Array(rest.suffix(limit)) : Array(rest.prefix(limit))
        var rows: [[String: Any]] = []
        var bytes = 0
        for message in selected {
            // Only text: never thinking, images or tool arguments.
            let body = message.blocks.filter { $0.kind == .text }.map(\.text).joined(separator: "\n")
            let row: [String: Any] = ["id": message.entryID, "role": message.role, "text": String(body.prefix(4000)), "truncated": body.count > 4000]
            let size = (try? JSONSerialization.data(withJSONObject: row).count) ?? 0
            if bytes + size > 48 * 1024 { break }
            rows.append(row)
            bytes += size
        }
        let value: [String: Any] = [
            "messages": rows,
            "nextCursor": (rows.last?["id"] as? String).map { $0 as Any } ?? request.after.map { $0 as Any } ?? NSNull(),
            "hasMore": rows.count < selected.count || (request.after != nil && rest.count > rows.count),
            "omittedEarlier": request.after == nil && rest.count > selected.count,
        ]
        let text = (try? JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes])).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        return .init(text: text, sessionID: sessionID)
    }

    /// Server queue. A report (context only, no turn) for a harness thread: a note the model reads and the thread doesn't
    /// show, deferred past calls in flight by the harness. False when the thread can't take it now.
    func deliverHarnessReport(toAgent agentID: AgentID, text: String) -> Bool {
        guard let thread = rpcThread(forAgent: agentID), thread.isServable, thread.session.isAlive else { return false }
        return thread.session.send(.addMessage(message: text, customType: "shepherd-peer-report", display: false, triggerTurn: false))
    }
}
