import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdTestSupport
@testable import ShepherdSessions

@Suite("Worker returns", .integrationTimeLimit)
struct WorkReportDeliveryTests {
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
        _ = try await pi.send(middle, delivery: .steer, operationID: between, from: running)
        _ = try await pi.send(text, delivery: .steer, operationID: paste, from: running)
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
        _ = try await pi.send(middle, delivery: .steer, operationID: between, from: running)
        _ = try await pi.send(text, delivery: .steer, images: [image], operationID: paste, from: running)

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
        for words in [text, "edited", text] {
            #expect(try await pi.queue(.edit(id: id, text: words), from: running).failureCode == nil)
        }
        #expect(try await pi.snapshot().queue?.items.first?.workReportBatch == nil)
        pi.release(1)
        pi.release(2)
        let settled = try await pi.snapshot { !$0.running && $0.messages.contains { $0.blocks.first?.text == text } }
        #expect(settled.messages.flatMap(\.workReports).isEmpty)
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
