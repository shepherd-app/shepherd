import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdTestSupport
@testable import ShepherdSessions

@Suite("Worker returns", .integrationTimeLimit)
struct WorkReportDeliveryTests {
    /// Waits for `count` prompts, recording what pi had seen and what the host held when it stalls.
    private func waitForPrompts(_ pi: PiAgent, count: Int) async throws {
        do {
            _ = try await pi.waitForStdin("prompt", count: count)
        } catch {
            let seen = pi.stdin("prompt").count
            let held = (try? await pi.thread { $0.items.map { "\($0.entry.text.prefix(24)):\($0.entry.state)" } }) ?? ["unreadable"]
            Issue.record("stalled waiting for prompt \(count) (pi saw \(seen)); host items: \(held.joined(separator: " | "))")
            throw error
        }
    }

    @Test(arguments: [false, true])
    func unsteerPreservesReportOccurrenceAcrossHumanPaste(returnReport: Bool) async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let pi = try await PiAgent.launch(on: host, engine: .kestrel)
        _ = try await pi.send("tools:1 build", from: try await pi.ready())
        let running = try await pi.snapshot { $0.running && $0.provisional.contains { $0.toolCallID != nil && $0.status == "running" } }
        let text = "tools:0 identical", middle = "tools:0 intervening"
        let report = NativeWorkReport(work: 1, title: "Docs", status: .finished, body: text,
                                      threadID: nil, pullRequestNumber: nil, clippedSummary: nil)
        let batch = NativeWorkReportBatch(prompt: text, reports: [(0, report)])
        #expect(await host.server.pushMessage(toAgent: pi.agent.id, text: text, workReportBatch: batch))
        let queued = try await pi.snapshot { $0.queue?.items.count == 1 }
        let worker = try #require(queued.queue?.items.first?.id)
        let between = UUID(), paste = UUID()
        #expect(try await pi.queue(.steer(ids: [worker]), from: running).failureCode == nil)
        _ = try await pi.waitForStdin("prompt", count: 2)
        let middleSent = try await pi.send(middle, delivery: .steer, operationID: between, from: running)
        try #require(middleSent == .accepted(operationID: between))
        let pasteSent = try await pi.send(text, delivery: .steer, operationID: paste, from: running)
        try #require(pasteSent == .accepted(operationID: paste))
        // Both steers have reached pi: matching never sees a send still on its way.
        try await waitForPrompts(pi, count: 4)
        // If pi has dequeued the report but not yet announced it, the suffix belongs to the person.
        let suffix = try await pi.thread { RPCThreadState.QueueRestoration($0).match([middle, text]).compactMap(\.owned) }
        #expect(suffix == [between, paste])
        let selected = returnReport ? worker : paste
        #expect(try await pi.queue(.unsteer(id: selected), from: running).failureCode == nil)
        _ = try await pi.waitForStdin("prompt", count: 6)
        let replay = pi.stdin("prompt").suffix(2)
        #expect(replay.compactMap { $0["message"] as? String } == (returnReport ? [middle, text] : [text, middle]))
        #expect(replay.map { $0["workerReport"] as? Bool == true } == [!returnReport, false])
        pi.finishTool(1)
        let done = try await pi.snapshot { !$0.running && $0.queue?.items.isEmpty == true && $0.messages.contains { $0.operationID == selected } }
        let rows = done.messages.filter { $0.role == "user" }.suffix(3)
        #expect(rows.compactMap(\.operationID) == (returnReport ? [between, paste, worker] : [worker, between, paste]))
        #expect(rows.filter { $0.workReportBatch != nil }.compactMap(\.operationID) == [worker])
        #expect(rows.flatMap(\.workReports) == [report])
    }

    @Test(arguments: [false, true])
    func interruptedRestoreKeepsHumanImageAfterReportDequeued(cancel: Bool) async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let pi = try await PiAgent.launch(on: host, engine: .kestrel)
        _ = try await pi.send("tools:1 build", from: try await pi.ready())
        let running = try await pi.snapshot { $0.running && $0.provisional.contains { $0.toolCallID != nil && $0.status == "running" } }
        let text = "tools:0 identical", middle = "tools:0 intervening"
        let report = NativeWorkReport(work: 1, title: "Docs", status: .finished, body: text,
                                      threadID: nil, pullRequestNumber: nil, clippedSummary: nil)
        let batch = NativeWorkReportBatch(prompt: text, reports: [(0, report)])
        #expect(await host.server.pushMessage(toAgent: pi.agent.id, text: text, workReportBatch: batch))
        let queued = try await pi.snapshot { $0.queue?.items.count == 1 }
        let worker = try #require(queued.queue?.items.first?.id)
        let between = UUID(), paste = UUID()
        let image = NativeImage(mimeType: "image/png", data: Data([1, 2, 3]), name: "human.png")
        #expect(try await pi.queue(.steer(ids: [worker]), from: running).failureCode == nil)
        _ = try await pi.waitForStdin("prompt", count: 2)
        let middleSent = try await pi.send(middle, delivery: .steer, operationID: between, from: running)
        try #require(middleSent == .accepted(operationID: between))
        let pasteSent = try await pi.send(text, delivery: .steer, images: [image], operationID: paste, from: running)
        try #require(pasteSent == .accepted(operationID: paste))
        // Both steers have reached pi before the hold and the tool's release.
        try await waitForPrompts(pi, count: 4)

        try Data().write(to: host.dir.appendingPathComponent("hold-steer-start"))
        let release = host.dir.appendingPathComponent("release-steer-start")
        defer { try? Data().write(to: release) }
        pi.finishTool(1)
        try await eventually("only the human suffix remains in pi") {
            try await pi.thread { $0.piSteering == [middle, text] }
        }
        try await pi.thread { thread in
            thread.onPrepareRecovery = { [weak thread] _, _, _, completion in
                if cancel { thread?.cancelPreparingPrompts() }
                completion(cancel) // A late successful save cannot undo cancellation.
            }
        }
        let result = try await pi.queue(.unsteer(id: between), from: running)
        #expect(result.failureCode == (cancel ? "send_cancelled" : "persist_failed"))
        try await pi.thread { thread in
            #expect(thread.items.filter { $0.entry.state == .steering }.map { $0.entry.id } == [worker])
            #expect(thread.items.filter { $0.entry.state == .queued }.map { $0.entry.id } == [paste, between])
            #expect(thread.items.first { $0.entry.id == paste }?.images == [image])
            #expect(thread.items.filter { $0.workReportBatch != nil }.map { $0.entry.id } == [worker])
        }
        try Data().write(to: release)
        let done = try await pi.snapshot { !$0.running && $0.messages.contains { $0.operationID == worker } }
        #expect(done.messages.flatMap(\.workReports) == [report])
        #expect(done.queue?.items.map(\.id) == [paste, between])
        #expect(done.queue?.items.first?.images.first?.name == image.name)
        #expect(done.queue?.items.allSatisfy { $0.workReportBatch == nil } == true)
        #expect(pi.stdin("prompt").count == 4)
    }

    @Test func editingAQueuedReturnCannotTransferItsAttribution() async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let pi = try await PiAgent.launch(on: host, engine: .kestrel)
        _ = try await pi.send("slow", from: try await pi.ready())
        let running = try await pi.snapshot { $0.running }
        let worker = AgentID(), now = Date()
        var lead = OrchestratorLead()
        let work = try lead.add(.init(title: "Finding", brief: "read", spaceID: SpaceID()), at: now)
        _ = lead.claim(work, thread: worker, branch: nil, at: now)
        // Claim leaves the work waiting; only started work can go quiet.
        _ = lead.started(work, thread: worker, model: nil)
        lead.quiet(worker, minutes: 20, at: now)
        let (text, batch) = OrchestratorText.updates(lead.updates, in: lead)
        #expect(await host.server.pushMessage(toAgent: pi.agent.id, text: text, workReportBatch: batch))
        let queued = try await pi.snapshot { $0.queue?.items.count == 1 }
        let id = try #require(queued.queue?.items.first?.id)
        let wire = try JSONDecoder().decode(NativeThreadSnapshot.self, from: JSONEncoder().encode(queued))
        #expect(wire.queue?.items.first?.workReportBatch == batch)
        #expect(wire.queue?.items.first?.workReports.first?.status == .quiet)
        _ = try await pi.send(text, from: running)
        let pair = try await pi.snapshot { $0.queue?.items.count == 2 }
        #expect(pair.queue?.items.last?.workReports.isEmpty == true)
        _ = try await pi.queue(.delete(id: try #require(pair.queue?.items.last?.id)), from: pair)
        for words in [text, "edited"] {
            #expect(try await pi.queue(.edit(id: id, text: words), from: running).failureCode == "read_only")
        }
        let kept = try await pi.snapshot().queue?.items.first
        #expect(kept?.text == text && kept?.workReportBatch == batch)
        pi.release(1)
        pi.release(2)
        let settled = try await pi.snapshot { !$0.running && $0.messages.contains { $0.blocks.first?.text == text } }
        #expect(settled.messages.flatMap(\.workReports) == batch.reports(in: text))
    }

    /// From the host's own projection to the drawn turns: reports steered in mid-run stay in the reply that read them, before and
    /// after the history is read again.
    @Test func aSteeredReturnStaysInTheTurnThatReadIt() async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let pi = try await PiAgent.launch(on: host, engine: .kestrel)
        _ = try await pi.send("tools:2 build", from: try await pi.ready())
        let running = try await pi.snapshot { s in s.running && s.provisional.contains { $0.toolCallID != nil && $0.status == "running" } }
        let worker = AgentID(), now = Date()
        var lead = OrchestratorLead()
        let work = try lead.add(.init(title: "Finding", brief: "read", spaceID: SpaceID()), at: now)
        _ = lead.claim(work, thread: worker, branch: nil, at: now)
        // Claim leaves the work waiting; only started work can go quiet.
        _ = lead.started(work, thread: worker, model: nil)
        lead.quiet(worker, minutes: 20, at: now)
        let (text, batch) = OrchestratorText.updates(lead.updates, in: lead)
        #expect(await host.server.pushMessage(toAgent: pi.agent.id, text: text, workReportBatch: batch))
        let queued = try await pi.snapshot { $0.queue?.items.count == 1 }
        #expect(try await pi.queue(.steer(ids: [try #require(queued.queue?.items.first?.id)]), from: running).failureCode == nil)
        _ = try await pi.waitForStdin("prompt", count: 2)
        pi.finishTool(1)
        pi.finishTool(2)
        let done = try await pi.snapshot("the steer to land") { !$0.running && $0.messages.contains { $0.workReportBatch != nil } }

        func check(_ messages: [NativeThreadMessage], _ when: Comment) throws {
            #expect(messages.first { $0.workReportBatch != nil }?.origin == .steered, when)
            let turns = nativeTurns(messages)
            // The stub opens with an exchange of its own; then the prompt, and one reply holding the reports.
            #expect(turns.map(\.isUser) == [true, false, true, false], when)
            let drawn = nativeTurnPresentation(try #require(turns.last).messages, live: false).items.contains {
                if case .workReports(_, let reports, _) = $0 { reports == batch.reports(in: text) } else { false }
            }
            #expect(drawn, when)
        }
        try check(done.messages, "as it settled")
        host.server.originStore.flush()
        var reread = done.messages
        for index in reread.indices {
            reread[index].origin = nil
            reread[index].workReportBatch = nil
        }
        host.server.originStore.reports(done.piSessionID).restore(in: &reread)
        try check(reread, "from its receipt")
    }

    @Test func onlyThePersonsPasteReachesTheQueueChildDispatcher() throws {
        let thread = try ThreadEventTests.Thread(bootstrap: false)
        defer { thread.stop() }
        let report = NativeWorkReport(work: 1, title: "Finding", status: .quiet, body: "done",
                                      threadID: nil, pullRequestNumber: nil, clippedSummary: nil)
        let text = "Warning\n" + report.body
        let batch = NativeWorkReportBatch(prompt: text, reports: [("Warning\n".utf8.count, report)])
        let sent = NativeQueuedMessage(id: UUID(), text: text, sentAt: 0)
        let paste = NativeQueuedMessage(id: UUID(), text: text, sentAt: 1)
        thread.queue.sync {
            let state = thread.state
            state.paused = true
            state.items = [.init(entry: sent, images: [], workReportBatch: batch), .init(entry: paste, images: [])]
            let original = state.items
            var calls: [UUID] = []
            state.dispatchQueueChild = { id, prompt, _, finish in
                calls.append(id)
                #expect(prompt == text)
                finish(nil)
            }
            var result: NativeThreadResult?
            state.perform(.subagent(id: sent.id), operationID: UUID()) { result = $0 }
            #expect(result?.failureCode == "read_only")
            #expect(calls.isEmpty && state.items == original && state.startingQueueChild == nil)
            state.perform(.subagent(id: paste.id), operationID: UUID()) { result = $0 }
            #expect(calls == [paste.id])
            #expect(state.items == [original[0]])
        }
    }

    @Test func queuedReportsStayOutOfSubagentsAcrossPullEnrichmentAndLegacyReviewUpgrade() async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let pi = try await PiAgent.launch(on: host, engine: .kestrel)
        _ = try await pi.ready()
        let id = pi.agent.id, space = pi.agent.spaceID, now = Date()
        let reviewed = AgentID(), reader = AgentID(), docsWorker = AgentID()
        let operation = UUID()
        let wake = try await host.server.commitStateOffQueue { state -> OrchestratorWake in
            var lead = OrchestratorLead()
            let first = try lead.add(.init(title: "A", brief: "Make", spaceID: space), at: now)
            _ = lead.claim(first, thread: reviewed, branch: "a", at: now)
            _ = lead.started(first, thread: reviewed, model: nil)
            lead.turnEnded(reviewed, text: "Done", pullRequest: .init(number: 1, url: "a", merged: false, head: "abc"), at: now)
            lead.updates.removeAll()
            let review = try lead.add(.init(title: "Review", brief: "Read", spaceID: space, reviews: first), at: now)
            _ = lead.claim(review, thread: reader, branch: "review", at: now)
            _ = lead.started(review, thread: reader, model: nil)
            lead.turnEnded(reader, text: "Approved tools:0", pullRequest: nil, at: now)
            let docs = try lead.add(.init(title: "Docs", brief: "Write", spaceID: space), at: now)
            _ = lead.claim(docs, thread: docsWorker, branch: "docs", at: now)
            lead.turnEnded(docsWorker, text: "Done tools:0", pullRequest: nil, at: now)
            let reserved = try #require(OrchestratorWake.reserve(&lead, reconcile: false, newID: operation))
            let index = try #require(state.agents.firstIndex { $0.id == id })
            state.agents[index].orchestrator = lead
            return reserved
        }
        let original = try #require(wake.report)
        let calls = Locked<[UUID]>([])
        try await pi.thread { thread in
            thread.paused = true
            thread.items = [.init(entry: NativeQueuedMessage(id: operation, text: original.text, sentAt: 0),
                                  images: [], goesAlone: true, workReportBatch: original.batch)]
            thread.dispatchQueueChild = { itemID, _, _, finish in
                calls.withValue { $0.append(itemID) }
                finish(nil)
            }
            thread.commit()
        }
        let queued = try await pi.snapshot { $0.queue?.items.map(\.id) == [operation] }
        #expect(queued.queue?.items.first?.canRunInSubagent == false)
        #expect(try await pi.queue(.subagent(id: operation), from: queued).failureCode == "read_only")
        #expect(calls.current.isEmpty)

        // Legacy review upgrade + late PR enrichment reuses the operation and deduplicates against the queued report.
        let retryID = UUID()
        let retry = try await host.server.commitStateOffQueue { state -> OrchestratorWake in
            let index = try #require(state.agents.firstIndex { $0.id == id })
            var lead = try #require(state.agents[index].orchestrator)
            lead.updates[0].deliveryRevision = nil
            lead.pullRequestSeen(docsWorker, .init(number: 42, url: "docs", merged: false), at: now)
            lead = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
            let reserved = try #require(OrchestratorWake.reserve(&lead, reconcile: false, newID: retryID))
            state.agents[index].orchestrator = lead
            return reserved
        }
        let replay = try #require(retry.report)
        #expect(retry.operation == operation)
        #expect(replay.text.contains("PR #42") && replay.batch != original.batch)
        #expect(try await pi.thread { retry.survived(in: $0) })
        #expect(await host.server.pushMessage(toAgent: id, text: replay.text, wake: retry))
        #expect(try await pi.snapshot().queue?.items.map(\.id) == [operation])
        #expect(try await pi.queue(.subagent(id: operation), from: queued).failureCode == "read_only")
        #expect(calls.current.isEmpty)

        // A moved PR head on a legacy review reserves a new stale-warning report; it stays out of subagents too.
        let staleID = UUID()
        let staleWake = try await host.server.commitStateOffQueue { state -> OrchestratorWake in
            let index = try #require(state.agents.firstIndex { $0.id == id })
            var lead = try #require(state.agents[index].orchestrator)
            lead.updates[0].deliveryRevision = nil
            lead.pullRequestSeen(reviewed, .init(number: 1, url: "a", merged: false, head: "def"), at: now)
            lead = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
            let reserved = try #require(OrchestratorWake.reserve(&lead, reconcile: false, newID: staleID))
            state.agents[index].orchestrator = lead
            return reserved
        }
        let staleReport = try #require(staleWake.report)
        #expect(staleWake.operation != operation && staleReport.text.contains("STALE"))
        let pasteID = UUID()
        try await pi.thread { thread in
            thread.items.append(.init(entry: NativeQueuedMessage(id: staleWake.operation, text: staleReport.text, sentAt: 1),
                                      images: [], goesAlone: true, workReportBatch: staleReport.batch))
            thread.items.append(.init(entry: NativeQueuedMessage(id: pasteID, text: staleReport.text, sentAt: 2), images: []))
            thread.commit()
        }
        let withPaste = try await pi.snapshot { $0.queue?.items.map(\.id) == [operation, staleWake.operation, pasteID] }
        #expect(withPaste.queue?.items.map(\.canRunInSubagent) == [false, false, true])
        #expect(try await pi.queue(.subagent(id: staleWake.operation), from: withPaste).failureCode == "read_only")
        #expect(calls.current.isEmpty)
        #expect(try await pi.queue(.subagent(id: pasteID), from: withPaste).failureCode == nil)
        #expect(calls.current == [pasteID])
        let remaining = try await pi.snapshot { $0.queue?.items.map(\.id) == [operation, staleWake.operation] }
        #expect(remaining.queue?.items.map(\.canRunInSubagent) == [false, false])
    }
    /// Stub RPC on both paths: Pi's extension receipt and the other harnesses' direct delivery.
    @Test(arguments: [AgentEngine.pi, .kestrel, .muse, .claude, .codex, .antigravity])
    func onlyTheHostDeliveryIsAttributed(engine: AgentEngine) async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let pi = try await PiAgent.launch(on: host, engine: engine)
        _ = try await pi.ready()
        let worker = AgentID(), now = Date()
        var lead = OrchestratorLead()
        let work = try lead.add(.init(title: "Finding", brief: "read", spaceID: SpaceID()), at: now)
        let claimed = lead.claim(work, thread: worker, branch: nil, at: now)
        #expect(claimed)
        lead.needsPerson(worker, "Which one?", tellLead: true, at: now)
        let (text, batch) = OrchestratorText.updates(lead.updates, in: lead)
        let id = pi.agent.id
        if engine == .pi {
            let client = try ExtensionClient(path: host.socketPath)
            defer { client.closeConnection() }
            try client.send(.helloAgent(agentID: id))
            try await eventually("extension registration") {
                await host.server.pushMessage(toAgent: id, text: text, workReportBatch: batch)
            }
            guard case .message(let delivery, let words, .task) = try client.readReply() else {
                Issue.record("Missing worker delivery")
                return
            }
            #expect(words == text)
            try client.send(.peerMessageReceived(agentID: id, deliveryID: delivery))
            _ = try await pi.waitForStdin("prompt")
        } else {
            #expect(await host.server.pushMessage(toAgent: id, text: text, workReportBatch: batch))
        }
        let delivered = try await pi.snapshot("saved return") { !$0.running && $0.messages.contains { $0.workReportBatch != nil } }
        #expect(pi.stdin("prompt").first?["message"] as? String == text)
        #expect(pi.stdin("prompt").first?["workerReport"] as? Bool == true)
        host.server.originStore.flush()
        var reopened = delivered.messages
        for index in reopened.indices {
            reopened[index].workReportBatch = nil
            reopened[index].operationID = nil
        }
        host.server.originStore.reports(delivered.piSessionID).restore(in: &reopened)
        let restored = try #require(reopened.first { $0.workReportBatch == batch })
        #expect(restored.operationID == delivered.messages.first { $0.workReportBatch == batch }?.operationID)
        let reports = delivered.messages.flatMap(\.workReports)
        #expect(reports == batch.reports(in: text))
        #expect(reports.first?.status == .needsYou)
        #expect(reports.first?.body == "Which one?")
        _ = try await pi.send(text, from: delivered)
        let pasted = try await pi.snapshot("pasted prompt") { snapshot in
            !snapshot.running && snapshot.messages.filter { $0.role == "user" && $0.blocks.first?.text == text }.count == 2
        }
        #expect(pi.stdin("prompt").last?["workerReport"] == nil)
        #expect(pasted.messages.flatMap(\.workReports) == reports)
        #expect(pasted.messages.last { $0.role == "user" }?.workReportBatch == nil)
    }
}
