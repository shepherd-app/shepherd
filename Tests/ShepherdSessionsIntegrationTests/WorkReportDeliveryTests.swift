import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdTestSupport
@testable import ShepherdSessions

@Suite("Worker returns", .integrationTimeLimit)
struct WorkReportDeliveryTests {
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
