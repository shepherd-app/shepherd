import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdTestSupport
@testable import ShepherdSessions

@Suite("Worker returns", .integrationTimeLimit)
struct WorkReportDeliveryTests {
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
