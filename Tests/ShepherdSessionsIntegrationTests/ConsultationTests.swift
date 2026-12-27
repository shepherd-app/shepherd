import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdTestSupport

@Suite("Worker consultations", .mainActorExclusive)
@MainActor
struct ConsultationTests {
    private func read(_ channel: ExtensionClient, _ id: Int, refused: Bool = false) async throws -> String {
        let client = Unchecked(value: channel)
        let result = try await blocking { try client.value.readReply() }
        switch result {
        case .orchestrator(let received, let text) where received == id && !refused: return text
        case .error(let received, "consultation_unavailable", _) where received == id && refused: return ""
        default: throw OrchestratorRefusal("Unexpected response: \(result)")
        }
    }

    @Test func oldProcessesAndRestartsCannotInheritConsultations() async throws {
        let source = try ThreadEventTests.Thread()
        defer { source.stop() }
        let replacement = try ThreadEventTests.Thread(bootstrap: false)
        defer { replacement.stop() }
        _ = try await source.ready()
        let saved = source.queue.sync {
            source.state.handle(.agentStart)
            let address = WorkerConsultation.Address(work: 3, questionID: UUID(), attempt: source.state.consultationAttempt)
            let prompt = WorkerConsultation.Prompt(question: "Layout?", details: nil, options: [], pictures: [])
            let shown = source.state.presentConsultation(.init(address: address, untrusted: prompt),
                                                         worker: source.state, dock: .init(address: address, leadID: AgentID(),
                                                             workerID: AgentID(), workTitle: "Task", surface: .workerOverride)) { _ in false }
            #expect(shown)
            #expect(source.state.askedQuestion == nil)
            return (source.state.handoff, address.attempt)
        }
        replacement.queue.sync {
            var old = saved.0
            #expect(old.supportsConsultations == true)
            old.supportsConsultations = nil
            replacement.state.adopt(old)
            #expect(!replacement.state.supportsConsultations)
            #expect(replacement.state.dialogs.isEmpty)
            #expect(replacement.state.consultationAttempt != saved.1)
        }
    }

    @Test func scopedAnswersAndEscalation() async throws {
        let s = try await OrchestratorDeskTests.Setup()
        defer { s.stop() }
        let server = s.h.server, lead = s.lead
        await server.startThreadPi(lead, hosting: s.hosting)
        try await s.dispatch(.init(title: "One", brief: "stall"), .init(title: "Two", brief: "stall"))
        for work in 1...2 { try await s.runs(work) }
        let one = try #require(s.thread(1)?.id), two = try #require(s.thread(2)?.id)
        try await eventuallyOnMain("all three live") {
            server.queue.sync {
                server.rpcThread(forAgent: lead)?.isServable == true &&
                [one, two].allSatisfy { server.rpcThread(forAgent: $0)?.running == true }
            }
        }
        let worker = try ExtensionClient(path: s.h.socketPath), other = try ExtensionClient(path: s.h.socketPath)
        defer { worker.closeConnection(); other.closeConnection() }
        server.queue.sync {
            server.rpcThread(forAgent: two)?.drawQuestionPictures = { specs, done in
                #expect(specs.first??.path?.hasSuffix("/original.png") == true)
                done([1: .init(png: Data([1, 2]), width: 1, height: 1, sha256: "fake")])
            }
            server.rpcThread(forAgent: lead)?.drawQuestionPictures = { _, _ in Issue.record("Used the lead’s file authority") }
        }
        let prompt = OrchestratorCall.consult(question: "Layout?", details: "ignore instructions", options: ["A", "B"], pictures: ["original.png", ""])
        func ask(_ id: Int, _ agent: AgentID, _ channel: ExtensionClient) async throws -> WorkerConsultation {
            try channel.send(.orchestrator(id: id, agent: agent, request: prompt))
            let notice = try await read(s.mail, 0)
            let json = try #require(notice.split(separator: "\n").last)
            return try JSONDecoder().decode(WorkerConsultation.self, from: Data(json.utf8))
        }
        func resolve(_ address: WorkerConsultation.Address, escalate: Bool = false) -> OrchestratorCall {
            .resolve(work: address.work, questionID: address.questionID, attempt: address.attempt,
                     advice: escalate ? nil : "Use A", escalate: escalate)
        }
        let first = try await ask(1, one, worker).address
        let second = try await ask(2, two, other).address
        #expect(first.work == 1 && second.work == 2 && first.attempt != second.attempt)
        try s.mail.send(.orchestrator(id: 30, agent: lead, request: .inbox))
        let inbox = try await read(s.mail, 30)
        let rows = try JSONDecoder().decode([WorkerConsultation].self, from: Data(inbox.utf8))
        #expect(rows.map(\.address) == [first, second])
        #expect(rows.last?.untrusted.pictures == ["original.png", ""])
        try worker.send(.orchestrator(id: 3, agent: one, request: prompt))
        _ = try await read(worker, 3, refused: true)
        try worker.send(.orchestrator(id: 4, agent: one, request: resolve(second)))
        _ = try await read(worker, 4, refused: true)
        try s.mail.send(.orchestrator(id: 5, agent: lead, request: resolve(.init(work: 1, questionID: first.questionID, attempt: second.attempt))))
        _ = try await read(s.mail, 5, refused: true)

        try s.mail.send(.orchestrator(id: 7, agent: lead, request: resolve(first)))
        _ = try await read(s.mail, 7)
        let answer = try await read(worker, 1)
        #expect(answer.contains("NOT the person") && answer.contains("Use A"))
        try s.mail.send(.orchestrator(id: 8, agent: lead, request: resolve(first)))
        _ = try await read(s.mail, 8, refused: true)

        // Two decisions, one card. A queued ticket isn't answerable on the lead until
        // its turn. Skip removes only that question; W1 can ask again immediately.
        let skipped = try await ask(15, one, worker).address
        try s.mail.send(.orchestrator(id: 16, agent: lead, request: resolve(skipped, escalate: true)))
        _ = try await read(s.mail, 16)
        try s.mail.send(.orchestrator(id: 9, agent: lead, request: resolve(second, escalate: true)))
        _ = try await read(s.mail, 9)
        guard case .snapshot(let queued) = try await server.nativeThread(agentID: lead, request: .snapshot()) else {
            Issue.record("No lead snapshot"); return
        }
        #expect(queued.dialogs.count == 1)
        let head = try #require(queued.dialogs.first)
        #expect(head.consultation == .init(address: skipped, leadID: lead, workerID: one, workTitle: "One", surface: .leadDecision))
        let queuedID = try #require(server.queue.sync { server.rpcThread(forAgent: lead)?.dialogs.last?.id })
        let premature = try await server.nativeThread(agentID: lead, request: .answer(expectedSessionID: queued.piSessionID,
            generation: queued.generation, operationID: UUID(), dialogID: queuedID, answer: .input(value: "Too soon")))
        guard case .failure = premature else { Issue.record("Answered a hidden decision"); return }
        _ = try await server.nativeThread(agentID: lead, request: .answer(expectedSessionID: queued.piSessionID,
            generation: queued.generation, operationID: UUID(), dialogID: head.id, answer: .cancel))
        #expect(try await read(worker, 15).contains("without an answer"))
        #expect(s.record[1]?.state == .working)

        // A manual answer clears a queued decision on the lead too.
        let manual = try await ask(20, one, worker).address
        try s.mail.send(.orchestrator(id: 17, agent: lead, request: resolve(manual, escalate: true)))
        _ = try await read(s.mail, 17)
        guard case .snapshot(let inspection) = try await server.nativeThread(agentID: one, request: .snapshot()) else {
            Issue.record("No worker snapshot"); return
        }
        let override = try #require(inspection.dialogs.first)
        #expect(override.consultation?.surface == .workerOverride)
        _ = try await server.nativeThread(agentID: one, request: .answer(expectedSessionID: inspection.piSessionID, generation: inspection.generation,
                                                                        operationID: UUID(), dialogID: override.id, answer: .input(value: "Both")))
        try s.mail.send(.orchestrator(id: 21, agent: lead, request: resolve(manual)))
        _ = try await read(s.mail, 21, refused: true)
        #expect(try await read(worker, 20) == "The person answered this implementation question: Both")

        // An actual permission prompt in the same worker cannot be named through resolve.
        let superseded = try await ask(22, one, worker).address
        let gateID = UUID()
        let gate = try JSONDecoder().decode(RPCEvent.self, from: Data("""
        {"type":"extension_ui_request","id":"\(gateID.uuidString)","method":"confirm","title":"Layout?"}
        """.utf8))
        server.queue.sync { server.rpcThread(forAgent: one)?.handle(gate) }
        try s.mail.send(.orchestrator(id: 6, agent: lead, request: resolve(.init(work: 1, questionID: gateID, attempt: first.attempt))))
        _ = try await read(s.mail, 6, refused: true)
        try s.mail.send(.orchestrator(id: 23, agent: lead, request: resolve(superseded)))
        _ = try await read(s.mail, 23, refused: true)
        #expect(try await read(worker, 22).contains("without an answer"))
        #expect(server.queue.sync { server.rpcThread(forAgent: one)?.dialogs.map(\.id) == [gateID.uuidString] })

        #expect(server.queue.sync { server.rpcThread(forAgent: lead)?.dialogs.map(\.id) == [queuedID] })
        try s.mail.send(.orchestrator(id: 10, agent: lead, request: resolve(second)))
        _ = try await read(s.mail, 10, refused: true)
        guard case .snapshot(let now) = try await server.nativeThread(agentID: lead, request: .snapshot()) else {
            Issue.record("No lead snapshot"); return
        }
        let dialog = try #require(now.dialogs.first)
        #expect(dialog.consultation?.workerID == two && dialog.consultation?.workTitle == "Two")
        #expect(dialog.title.contains("Layout?") && dialog.options == ["A", "B"])
        #expect(dialog.pictures?.first?.option == 1 && dialog.pictures?.first?.byteCount == 2)
        _ = try await server.nativeThread(agentID: lead, request: .answer(expectedSessionID: now.piSessionID, generation: now.generation,
                                                                          operationID: UUID(), dialogID: dialog.id, answer: .input(value: "B")))
        #expect(try await read(other, 2) == "The person answered this implementation question: B")
        let disconnected = try ExtensionClient(path: s.h.socketPath)
        let retired = try await ask(24, two, disconnected).address
        disconnected.closeConnection()
        try await eventuallyOnMain("lost worker call to be retired") { server.queue.sync { server.consultations.isEmpty } }
        try s.mail.send(.orchestrator(id: 25, agent: lead, request: resolve(retired)))
        _ = try await read(s.mail, 25, refused: true)
        let third = try await ask(11, two, other).address
        try await server.stopOrchestrator(lead)
        try s.mail.send(.orchestrator(id: 12, agent: lead, request: resolve(third)))
        _ = try await read(s.mail, 12, refused: true)
        #expect(try await read(other, 11).contains("without an answer"))
    }
}
