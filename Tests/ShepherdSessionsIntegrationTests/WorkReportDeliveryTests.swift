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
        #expect(try await pi.thread { $0.items.first?.workReportBatch } == batch)
        for words in ["edited", text] {
            #expect(try await pi.queue(.edit(id: id, text: words), from: running).failureCode == nil)
        }
        #expect(try await pi.thread { $0.items.first?.workReportBatch } == nil)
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
        let reports = delivered.messages.flatMap(\.workReports)
        #expect(reports == batch.reports(in: text))
        #expect(reports.first?.status == .needsYou)
        #expect(reports.first?.body == "Which one?")
        _ = try await pi.send(text, from: delivered)
        let pasted = try await pi.snapshot("pasted prompt") { snapshot in
            !snapshot.running && snapshot.messages.filter { $0.role == "user" && $0.blocks.first?.text == text }.count == 2
        }
        #expect(pasted.messages.flatMap(\.workReports) == reports)
        #expect(pasted.messages.last { $0.role == "user" }?.workReportBatch == nil)
    }
}
