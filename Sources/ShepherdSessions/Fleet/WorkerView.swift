import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

extension FleetDispatch {
    /// Server queue. Resolve only from the durable W receipt, never from a client-supplied Mac.
    private func workerLink(_ query: WorkerRequest) -> (RemoteHostClient, FleetWorkerCall)? {
        let state = host.state()
        guard (try? checkOrchestrator(query.lead)) != nil,
              let work = state.agents.first(where: { $0.id == query.lead })?.orchestrator?[query.work],
              work.state == .working, let receipt = work.placement?.remote,
              receipt.dispatchID == query.dispatchID, receipt.agentID == query.worker, receipt.hostID != hostID,
              let record = outbound[receipt.dispatchID], record.matches(query, parent: hostID, target: receipt.hostID),
              record.commitSHA == receipt.commit, record.repoKey == receipt.repoKey,
              record.model == work.model, record.thinking == work.thinking?.rawValue,
              let call = FleetWorkerCall(query, record: record), call.fits,
              // The ledger advances on the server queue before the desk projects that revision.
              // In particular, answering can publish "working" before the write acknowledgement.
              let projected = receipt.revision, call.revision >= projected,
              state.spaces.contains(where: { !$0.hidden && $0.id == work.spaceID && $0.repoKey == receipt.repoKey }),
              speaks(receipt.hostID, for: record),
              peers().contains(where: { $0.hostID == receipt.hostID && $0.connected }),
              capabilities(of: receipt.hostID)?.contains(RemoteProtocol.fleetWorkerCapability) == true,
              let link = client(receipt.hostID) else { return nil }
        return (link, call)
    }

    func forwardWorker(_ query: WorkerRequest, id: Int, reply: @escaping (RemoteReply) -> Void) {
        let unavailable = RemoteReply.error(id: id, code: "worker_unavailable", message: "Refresh the worker on its original Mac.")
        guard query.fits, let (link, call) = workerLink(query), pendingViews.count < 32,
              pendingViews.insert(query.dispatchID).inserted else { return reply(unavailable) }
        Task {
            let view = try? await link.fleetWorker(call)
            queue.async { [self] in
                pendingViews.remove(query.dispatchID)
                // A response from an old link cannot outlive revocation, replacement or cancellation.
                guard let (active, current) = workerLink(query), active === link, let view else { return reply(unavailable) }
                switch query.action {
                case .inspect:
                    guard current == call, !view.accepted else { return reply(unavailable) }
                    let question = view.question.flatMap { Self.safeQuestion($0, ticket: $0.id) }
                    reply(.workerView(id: id, view: .init(dispatchID: query.dispatchID,
                        assistant: view.assistant.map(NativeRedaction.projectData), question: question)))
                case .answer:
                    guard view.accepted, current.revision >= call.revision else { return reply(unavailable) }
                    reply(.workerView(id: id, view: .init(dispatchID: query.dispatchID, accepted: true)))
                }
            }
        }
    }

    /// No lazy launch, transcript lookup, generic native request or fallback to a moved agent.
    func receiveWorker(_ call: FleetWorkerCall, from peer: UUID, id: Int, reply: @escaping (RemoteReply) -> Void) {
        let unavailable = RemoteReply.error(id: id, code: "worker_unavailable", message: "Refresh the worker.")
        let query = call.query
        guard !stopped, call.fits, peer != hostID, !isMoving(query.worker),
              let entry = inbound[query.dispatchID], entry.expectsResult, !entry.cancelledBySender, entry.finishingRun == nil,
              entry.record.matches(query, parent: peer, target: hostID),
              FleetWorkerCall(query, record: entry.record) == call,
              let agent = host.state().agents.first(where: { $0.id == query.worker }), agent.movedTo == nil,
              let origin = agent.dispatchedFrom, origin.dispatchID == query.dispatchID,
              origin.hostID == peer, origin.agentID == query.lead,
              let thread = workerThread(query.worker), thread.isServable, !thread.stopRequested,
              thread.session.isAlive, let session = thread.piSessionID else { return reply(unavailable) }

        let dialog = thread.dialogs.first
        let question = dialog.flatMap { Self.safeQuestion($0, ticket: thread.workerTicket.uuidString) }
        switch query.action {
        case .inspect:
            let rows = thread.history.suffix(32) + thread.live.suffix(32).filter(\.ended).map(\.value)
            let view = WorkerView(dispatchID: query.dispatchID, assistant: Self.excerpts(Array(rows)), question: question)
            reply(.workerView(id: id, view: view))
        case .answer(let ticket, let answer):
            guard let dialog, let question, question.id == ticket, Self.takes(answer, for: question) else {
                return reply(unavailable)
            }
            // Validation and native dispatch share one queue turn. RPC removes the dialog on successful
            // write; its ticket expires even if the harness immediately reuses the same dialog ID.
            thread.handle(.answer(expectedSessionID: session, generation: thread.generation, operationID: UUID(),
                                  dialogID: dialog.id, answer: answer)) { result in
                guard case .accepted = result else { return reply(unavailable) }
                reply(.workerView(id: id, view: .init(dispatchID: query.dispatchID, accepted: true)))
            }
        }
    }

    static func excerpts(_ rows: [NativeThreadMessage]) -> [String] {
        var result: [String] = []
        var remaining = 24 * 1024
        for row in rows.reversed() where row.role == "assistant" && !row.truncated {
            guard result.count < 16, row.blocks.count <= 64 else { continue }
            let parts = row.blocks.filter { $0.kind == .text }.map(\.text)
            guard parts.reduce(0, { $0 + $1.utf8.count }) <= remaining else { continue }
            let text = NativeRedaction.projectData(parts.joined(separator: "\n"))
            guard !text.isEmpty, let bytes = try? JSONEncoder().encode(text).count, bytes <= remaining else { continue }
            remaining -= bytes
            result.append(text)
        }
        return result.reversed()
    }

    /// Redacting an option would change the answer. Keep sensitive, oversized, and consent
    /// questions on their Mac. Rebuild the dialog so no prefill, images or other metadata ride along.
    static func safeQuestion(_ dialog: NativeThreadDialog, ticket: String) -> NativeThreadDialog? {
        let options = dialog.options ?? []
        guard UUID(uuidString: ticket) != nil, dialog.unavailable == nil, !dialog.title.isEmpty,
              options.count <= 32, dialog.title.utf8.count <= 8192, (dialog.message?.utf8.count ?? 0) <= 8192,
              options.allSatisfy({ $0.utf8.count <= 2048 }), !NativeHookPrompt.isConsent(dialog) else { return nil }
        let value = NativeThreadDialog(id: ticket, kind: dialog.kind, title: dialog.title,
            options: dialog.options, message: dialog.message, multiple: dialog.multiple)
        guard let size = try? JSONEncoder().encode(value).count, size <= 12 * 1024,
              ([dialog.title, dialog.message ?? ""] + options).allSatisfy({ NativeRedaction.projectData($0) == $0 }) else { return nil }
        return value
    }

    private static func takes(_ answer: NativeDialogAnswer, for dialog: NativeThreadDialog) -> Bool {
        switch answer {
        case .cancel: return true
        case .confirm: return dialog.kind == .confirm
        case .editor: return dialog.kind == .editor
        case .input: return dialog.kind == .input && dialog.multiple == nil
        case .select(let value): return dialog.kind == .select && dialog.multiple == nil && dialog.options?.contains(value) == true
        case .choices(let values, _):
            // The native handler validates counts, uniqueness, exact options and free text.
            return (dialog.kind == .select || dialog.kind == .input) && dialog.multiple != nil && values.count <= 32
        }
    }
}

private extension FleetDispatchRecord {
    func matches(_ request: WorkerRequest, parent: UUID, target: UUID) -> Bool {
        id == request.dispatchID && kind == .agentDispatch && orchestratorWork == request.work
            && parentHostID == parent && parentAgentID == request.lead && targetHostID == target
            && remoteAgentID == request.worker && state == .running && checkingDelivery != true
            && workerStarted == true && workerRevision != nil && cancelPending != true && movedOn == nil && closeReport == nil
    }
}
