import Foundation
import ShepherdCore

extension SessionServer {
    /// Observe off the request path. The host owns the delivery deadline, dialogs and
    /// operation identity. Only retryStartup can transfer an unread opening, once.
    @MainActor
    func followChild(_ initial: AgentStartupReceipt, hosting: ThreadHosting,
                     wanted: () -> Bool, report: (AgentStartupReceipt.Status) async -> Void) async {
        var receipt = initial
        attempts: while wanted() {
            for await event in receipt.updates {
                guard wanted() else { return }
                switch event {
                case .pending, .needsInput:
                    await report(event)
                case .working, .handled:
                    let sid = receipt.sessionID
                    let bound = await enqueueValue { self.agentID(forSession: sid) == initial.agentID }
                    if wanted() { await report(bound ? event : .cancelled) }
                    return
                case .ready, .cancelled:
                    await report(.cancelled)
                    return
                case .failed(let reason):
                    do {
                        // Failure is not an exit signal. The host checks the stopped
                        // session and exact unread opening before allowing any retry.
                        if receipt.openingID != nil,
                           let retry = try await retryStartup(receipt, launch: hosting.launch(), mcp: hosting.mcp) {
                            receipt = retry
                            continue attempts
                        }
                        await report(.failed(reason))
                    } catch {
                        await report(.failed((error as? AgentStartFailure)?.message ?? "Retry could not start."))
                    }
                    return
                }
            }
            if wanted() { await report(.cancelled) }
            return
        }
    }

    @MainActor
    func observePeerStartup(_ receipt: AgentStartupReceipt, parent: AgentID, hosting: ThreadHosting) {
        Task {
            await followChild(receipt, hosting: hosting, wanted: { true }) { status in
                let message: String
                switch status {
                case .pending, .working: return
                case .handled: message = "Opening command completed without starting a model turn."
                case .needsInput: message = "Needs input. Ask the person to answer in that thread."
                case .failed(let reason): message = "Opening turn not confirmed: \(reason) Inspect the thread before retrying."
                case .cancelled: message = "Start cancelled. Check the thread before sending more work."
                case .ready: return
                }
                let sent = AgentMessageFraming.framedMessage(from: "agent_spawn \(receipt.agentID.rawValue)", message)
                _ = await self.pushMessage(toAgent: parent, text: sent.text, agentMessage: sent.agent)
            }
        }
    }
}
