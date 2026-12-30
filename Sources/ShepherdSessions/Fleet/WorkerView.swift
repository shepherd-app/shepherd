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

    private struct PinnedReviewTarget: Equatable, Sendable {
        let source: OrchestratorRevision
        let project: Space
    }

    /// Reverse lookup from the assigned member, never a viewer command.
    func answerFact(_ request: FleetFactRequest, from peer: UUID, id: Int,
                    authorized: @escaping () -> Bool = { true },
                    reply: @escaping (RemoteReply) -> Void) {
        let unavailable = RemoteReply.error(id: id, code: "worker_unavailable", message: "Assignment unavailable.")
        let query = request.pin.query
        func factReply(_ answer: FleetFactRequest.Answer) -> RemoteReply {
            .workerView(id: id, view: .init(dispatchID: query.dispatchID,
                fact: .init(address: request.address, answer: answer)))
        }
        guard authorized(), servesWorkerFacts(), request.fits, peer != hostID,
              capabilities(of: peer)?.contains(RemoteProtocol.workerFactsCapability) == true,
              outbound[query.dispatchID]?.targetHostID == peer,
              let (link, current) = workerLink(query), current == request.pin,
              let lead = host.state().agents.first(where: { $0.id == query.lead })?.orchestrator,
              let item = lead[query.work], item.placement?.remote?.revision == current.revision else {
            return reply(unavailable)
        }
        if request.intent == .viewer {
            guard capabilities(of: peer)?.contains(RemoteProtocol.workerViewerProbeCapability) == true else {
                return reply(.error(id: id, code: "unsupported", message: "Viewer unavailable."))
            }
            return reply(factReply(hasAnswerViewer() ? .viewerReady : .needsPerson))
        }
        if request.intent == .review {
            if item.kind != .review {
                return reply(factReply(request.acceptsNoReview == true ? .noReview : .needsPerson))
            }
            guard let target = pinnedReviewTarget(item, in: lead, query: query, peer: peer),
                  pendingReviewFacts.count < 32, !pendingReviewFacts.contains(query.dispatchID) else {
                return reply(factReply(.needsPerson))
            }
            pendingReviewFacts.insert(query.dispatchID)
            let verify = verifyReviewOpen
            Task {
                let open = await verify(target.source, target.project)
                queue.async { [self] in
                    pendingReviewFacts.remove(query.dispatchID)
                    guard authorized(), !stopped, servesWorkerFacts(),
                          capabilities(of: peer)?.contains(RemoteProtocol.workerFactsCapability) == true,
                          outbound[query.dispatchID]?.targetHostID == peer,
                          let (active, latest) = workerLink(query), active === link, latest == request.pin,
                          let latestLead = host.state().agents.first(where: { $0.id == query.lead })?.orchestrator,
                          let latestItem = latestLead[query.work],
                          latestItem.placement?.remote?.revision == latest.revision else {
                        return reply(unavailable)
                    }
                    guard open, pinnedReviewTarget(latestItem, in: latestLead, query: query, peer: peer) == target else {
                        return reply(factReply(.needsPerson))
                    }
                    reply(factReply(ConsultationPolicy.assignmentFact(.review, lead: latestLead, item: latestItem)))
                }
            }
            return
        }
        reply(factReply(ConsultationPolicy.assignmentFact(request.intent, lead: lead, item: item)))
    }

    /// Reuse placement's verified source selection and pinned PR identity. Never infer a
    /// PR from the worker's prose, a similarly named branch, or the current tip of a checkout.
    private func pinnedReviewTarget(_ item: OrchestratorWork, in lead: OrchestratorLead,
                                    query: WorkerRequest, peer: UUID) -> PinnedReviewTarget? {
        guard let record = outbound[query.dispatchID], let head = record.commitSHA,
              let source = try? OrchestratorRevision.required(for: item, in: lead),
              item.kind == .review, item.reviews == source.source,
              source.source > 0, source.source < item.id,
              item.reviewingHead == head,
              let review = source.review, !review.merged, review.head == head,
              let ref = ForgeItemRef(link: review.url), ref.kind == .pullRequest,
              ref.number == review.number, ref.url == review.url,
              let repository = source.repository, repository == item.repository,
              "github.com/" + ref.repo.lowercased() == repository.key,
              let project = host.state().spaces.first(where: { $0.id == item.spaceID }),
              !project.hidden, !project.holdsThreads, project.id == record.spaceID,
              item.repository == OrchestratorRepository(key: record.repoKey, path: (project.path as NSString).expandingTildeInPath)
        else { return nil }
        if let remote = source.remote {
            guard remote.hostID == peer, let dependency = FleetWorkerDependency(work: source.source, remote: remote),
                  dependency == record.workerDependency,
                  authorizedSource(dependency, owner: query.lead, target: peer, project: project) else { return nil }
        } else {
            guard record.workerDependency == nil else { return nil }
        }
        return PinnedReviewTarget(source: source, project: project)
    }

    /// Only the inspecting UI connection can exchange this local ticket. Never persist one or
    /// accept an origin address from the UI. A new inspection supersedes that client's prior card.
    struct ViewerTicket {
        let viewer: UUID
        let peer: UUID
        let link: RemoteHostClient
        let inspected: FleetWorkerCall
        let question: WorkerConsultation
        let expires: Double
        let deadline = ContinuousClock.now.advanced(by: .seconds(60))
    }

    func pruneWorkerTickets() {
        guard !workerTickets.isEmpty else { return }
        workerTickets = workerTickets.filter { _, ticket in
            let id = ticket.inspected.query.dispatchID
            guard let record = outbound[id], record.targetHostID == ticket.peer, record.state == .running,
                  record.activity == "consulting", client(ticket.peer) === ticket.link,
                  record.matches(ticket.inspected.query, parent: hostID, target: ticket.peer),
                  FleetWorkerCall(ticket.inspected.query, record: record) == ticket.inspected else { return false }
            return ticket.expires > now && ticket.deadline > .now
        }
    }

    private func authorize(_ call: FleetWorkerCall, viewer: UUID, link: RemoteHostClient) -> FleetWorkerCall? {
        let query = call.query
        guard case .answer(let address, let option) = query.action else { return call }
        guard let ticket = workerTickets[address.questionID], ticket.viewer == viewer, ticket.link === link,
              let record = outbound[query.dispatchID], ticket.peer == record.targetHostID,
              address.attempt == ticket.question.address.attempt, address.work == query.work,
              ticket.question.routine?.prompt.options.indices.contains(option) == true else { return nil }
        let read = WorkerRequest(lead: query.lead, work: query.work, dispatchID: query.dispatchID, worker: query.worker)
        guard FleetWorkerCall(read, record: record) == ticket.inspected else { return nil }
        // Consume every copy before scheduling any network I/O, including on timeout or lost ACK.
        workerTickets = workerTickets.filter { $0.value.question.address != ticket.question.address }
        let answer = WorkerRequest(lead: query.lead, work: query.work, dispatchID: query.dispatchID, worker: query.worker,
                                   action: .answer(address: ticket.question.address, option: option))
        return FleetWorkerCall(answer, record: record)
    }

    private func issue(_ question: WorkerConsultation, viewer: UUID, call: FleetWorkerCall,
                       link: RemoteHostClient) -> WorkerConsultation? {
        pruneWorkerTickets()
        let query = call.query
        guard question.address.work == query.work, let routine = question.routine,
              let record = outbound[query.dispatchID], record.activity == "consulting", let peer = record.targetHostID else { return nil }
        workerTickets = workerTickets.filter { $0.value.viewer != viewer || $0.value.inspected.query.dispatchID != query.dispatchID }
        guard workerTickets.count < 256 else { return nil }
        let ticket = UUID()
        workerTickets[ticket] = ViewerTicket(viewer: viewer, peer: peer, link: link, inspected: call,
                                             question: question, expires: now + 60_000)
        return .init(address: .init(work: query.work, questionID: ticket, attempt: question.address.attempt),
                     untrusted: routine.prompt)
    }

    func forwardWorker(_ query: WorkerRequest, viewer: UUID, id: Int, authorized: @escaping () -> Bool,
                       reply: @escaping (RemoteReply) -> Void) {
        let unavailable = RemoteReply.error(id: id, code: "worker_unavailable", message: "Refresh the worker on its original Mac.")
        pruneWorkerTickets()
        guard authorized(), query.fits, let (link, local) = workerLink(query), pendingViews.count < 32,
              !pendingViews.contains(query.dispatchID),
              let call = authorize(local, viewer: viewer, link: link) else { return reply(unavailable) }
        pendingViews.insert(query.dispatchID)
        let transport = workerTransport
        Task {
            let unknown = RemoteReply.error(id: id, code: "outcome_unknown", message: "Refresh the worker. Do not replay the answer.")
            let view: WorkerView?
            do {
                view = try await transport(link, call)
            } catch RemoteHostClientError.rejected {
                queue.async { [self] in
                    pendingViews.remove(query.dispatchID)
                    reply(unavailable)
                }
                return
            } catch {
                view = nil
            }
            queue.async { [self] in
                pendingViews.remove(query.dispatchID)
                guard authorized(), let (active, current) = workerLink(query), active === link,
                      let view, view.matches(query) else {
                    if case .answer = query.action { return reply(unknown) }
                    return reply(unavailable)
                }
                switch query.action {
                case .inspect:
                    guard current == call, !view.accepted else { return reply(unavailable) }
                    let question = view.question.flatMap { issue($0, viewer: viewer, call: call, link: link) }
                    reply(.workerView(id: id, view: .init(dispatchID: query.dispatchID,
                        assistantMessages: view.assistantMessages, question: question)))
                case .answer:
                    guard current.revision >= call.revision else { return reply(unknown) }
                    reply(.workerView(id: id, view: .init(dispatchID: query.dispatchID, accepted: true)))
                }
            }
        }
    }

    /// No native dialog lookup, answer, excerpt, or arbitrary native request. Even a byte-for-byte
    /// imitation of a consultation in any adapter's output cannot create a pending tool invocation.
    func receiveWorker(_ call: FleetWorkerCall, from peer: UUID, id: Int, reply: @escaping (RemoteReply) -> Void) {
        let unavailable = RemoteReply.error(id: id, code: "worker_unavailable", message: "Refresh the worker.")
        let query = call.query
        guard !stopped, call.fits, peer != hostID, !isMoving(query.worker),
              let entry = inbound[query.dispatchID], entry.expectsResult, !entry.cancelledBySender, entry.finishingRun == nil,
              entry.record.matches(query, parent: peer, target: hostID),
              FleetWorkerCall(query, record: entry.record) == call,
              let agent = host.state().agents.first(where: { $0.id == query.worker }), agent.movedTo == nil,
              let origin = agent.dispatchedFrom, origin.dispatchID == query.dispatchID, origin.orchestratorWork == query.work,
              origin.hostID == peer, origin.agentID == query.lead,
              let thread = workerThread(query.worker), thread.isServable, !thread.stopRequested,
              thread.session.isAlive else { return reply(unavailable) }
        let pending = consultations[query.dispatchID]
        let live = pending.flatMap { item -> WorkerConsultation? in
            guard item.published, let notice = item.notice, item.lead == query.lead, item.worker == query.worker, notice.address.work == query.work,
                  notice.routine != nil, item.thread === thread, item.peer == peer, item.expires > .now,
                  thread.running, thread.dialogs.isEmpty, notice.address.attempt == thread.fleetAttempt,
                  entry.record.activity == "consulting" else { return nil }
            return notice
        }
        switch query.action {
        case .inspect:
            let saved = thread.history.suffix(32).count { $0.role == "assistant" }
            let recent = thread.live.suffix(32).count { $0.ended && $0.value.role == "assistant" }
            reply(.workerView(id: id, view: .init(dispatchID: query.dispatchID, assistantMessages: saved + recent, question: live)))
        case .answer(let address, let option):
            guard let live, live.address == address, live.untrusted.options.indices.contains(option) else { return reply(unavailable) }
            endConsultation(query.dispatchID, choice: option)
            reply(.workerView(id: id, view: .init(dispatchID: query.dispatchID, accepted: true)))
        }
    }
}

extension FleetDispatchRecord {
    func matches(_ request: WorkerRequest, parent: UUID, target: UUID) -> Bool {
        id == request.dispatchID && kind == .agentDispatch && orchestratorWork == request.work
            && parentHostID == parent && parentAgentID == request.lead && targetHostID == target
            && remoteAgentID == request.worker && state == .running && checkingDelivery != true
            && workerStarted == true && workerRevision != nil && cancelPending != true && movedOn == nil && closeReport == nil
    }
}
