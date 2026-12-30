import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

@Suite("Worker consultations", .mainActorExclusive)
@MainActor
struct ConsultationTests {
    /// A running RPC process can precede the desk recording a live assignment.
    /// A consultation requires both, especially before a test detaches the desk.
    private func readyWorker(_ work: Int, in s: OrchestratorDeskTests.Setup) async throws -> AgentID {
        try await s.runs(work)
        let worker = try #require(s.thread(work)?.id)
        let server = s.h.server
        try await eventuallyOnMain("assignment and worker ready") {
            s.record[work]?.state == .working && server.queue.sync { server.rpcThread(forAgent: worker)?.running == true }
        }
        return worker
    }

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
                                                             workerID: AgentID(), workTitle: "Task", surface: .workerOverride)) { _ in .unavailable }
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

    // A worker can outlive its lead process across a restart. Start from the
    // dispatch record, not from a synthetic user prompt, and let a missing turn
    // or failed delivery fall back to a single human decision.
    @Test(arguments: ["timeout", "disconnect", "override", "skip", "race"])
    func wakeAndFallback(_ mode: String) async throws {
        let s = try await OrchestratorDeskTests.Setup()
        defer { s.stop() }
        let server = s.h.server, lead = s.lead
        try await s.dispatch(.init(title: "Layout", brief: "stall"))
        let one = try await readyWorker(1, in: s)
        #expect(server.queue.sync { server.rpcThread(forAgent: lead) == nil })
        let channel = try ExtensionClient(path: s.h.socketPath)
        defer { channel.closeConnection() }
        try channel.send(.orchestrator(id: 1, agent: one, request: .consult(question: "report.format", details: nil,
                                                                          options: nil, pictures: nil)))
        let message = try await read(s.mail, 0)
        let notice = try JSONDecoder().decode(WorkerConsultation.self, from: Data(try #require(message.split(separator: "\n").last).utf8))
        let address = notice.address
        if mode == "disconnect" {
            s.mail.closeConnection()
        } else {
            // No turn or reply follows the accepted notice. Fire the same watchdog as the timer.
            server.queue.sync { server.consultationUnanswered(address.questionID) }
        }
        try await eventuallyOnMain("lead decision") { server.queue.sync { server.rpcThread(forAgent: lead)?.dialogs.count == 1 } }
        server.queue.sync { server.consultationUnanswered(address.questionID) }
        guard case .snapshot(let card) = try await server.nativeThread(agentID: lead, request: .snapshot()),
              case .snapshot(let inspection) = try await server.nativeThread(agentID: one, request: .snapshot()) else {
            Issue.record("Missing live views"); return
        }
        #expect(card.dialogs.count == 1 && card.dialogs.first?.consultation?.address == address)
        let id = try #require(card.dialogs.first?.id)
        // One queued input, held only by the decision. Neither a second answer
        // nor a second wake may drain this same item again.
        server.queue.sync {
            server.rpcThread(forAgent: lead)?.items.append(.init(entry: .init(id: UUID(), text: "stall", images: [], sentAt: 1), images: []))
            server.rpcThread(forAgent: lead)?.drainIfReady()
        }
        #expect(server.queue.sync { server.rpcThread(forAgent: lead)?.items.count == 1 })
        let action = NativeThreadRequest.answer(expectedSessionID: card.piSessionID, generation: card.generation,
            operationID: UUID(), dialogID: id, answer: mode == "skip" ? .cancel : .input(value: "Bullets"))
        let override = NativeThreadRequest.answer(expectedSessionID: inspection.piSessionID, generation: inspection.generation,
            operationID: UUID(), dialogID: id, answer: .input(value: "Table"))
        if mode == "race" {
            async let a = server.nativeThread(agentID: lead, request: action)
            async let b = server.nativeThread(agentID: one, request: override)
            let results = try await [a, b]
            #expect(results.filter { if case .accepted = $0 { return true }; return false }.count == 1)
        } else {
            _ = try await server.nativeThread(agentID: mode == "override" ? one : lead, request: mode == "override" ? override : action)
        }
        let result = try await read(channel, 1)
        #expect(result.contains(mode == "skip" ? "without an answer" : "selected option"))
        try await eventuallyOnMain("queued message released") {
            server.queue.sync { server.rpcThread(forAgent: lead)?.running == true }
        }
        #expect(server.queue.sync {
            server.consultations.isEmpty && server.rpcThread(forAgent: lead)?.turnSequence == 1 &&
                server.rpcThread(forAgent: lead)?.items.isEmpty == true
        })
    }

    @Test func recordedEngineeringAnswersNeedNoLeadTurnOrUserAction() async throws {
        let s = try await OrchestratorDeskTests.Setup()
        defer { s.stop() }
        let server = s.h.server, lead = s.lead
        try await s.dispatch(.init(title: "Layout", brief: "stall"))
        let worker = try await readyWorker(1, in: s)
        #expect(s.thread(1)?.worktreeBase == "main")
        let channel = try ExtensionClient(path: s.h.socketPath)
        defer { channel.closeConnection() }
        for (index, pair) in [("work.base", "comparison base: main"), ("tests.scope", "narrowest checks"),
                              ("build.contention", "shared build queue")].enumerated() {
            let request = OrchestratorCall.consult(question: pair.0, details: nil, options: nil, pictures: nil)
            try channel.send(.orchestrator(id: index + 1, agent: worker, request: request))
            let reply = try await read(channel, index + 1)
            #expect(reply.contains(pair.1) && reply.contains("NOT the person"))
            #expect(server.queue.sync {
                server.consultations.isEmpty && server.rpcThread(forAgent: lead) == nil &&
                    server.rpcThread(forAgent: worker)?.dialogs.isEmpty == true &&
                    server.rpcThread(forAgent: worker)?.questions.isEmpty == true
            })
        }
        try s.mail.send(.orchestrator(id: 4, agent: lead, request: .inbox))
        #expect(try await read(s.mail, 4) == "[]")
    }

    @Test func changeWorkersNeedNoReviewSelectionEvenOnRepeat() async throws {
        let s = try await OrchestratorDeskTests.Setup()
        defer { s.stop() }
        let server = s.h.server, lead = s.lead
        try await s.dispatch(.init(title: "Change one", brief: "stall"), .init(title: "Change two", brief: "stall"))
        for work in 1...2 {
            let worker = try await readyWorker(work, in: s)
            let channel = try ExtensionClient(path: s.h.socketPath)
            defer { channel.closeConnection() }
            for id in 1...2 {
                let ask = OrchestratorCall.consult(question: "review.target", details: nil, options: nil, pictures: nil)
                try channel.send(.orchestrator(id: id, agent: worker, request: ask))
                let text = try await read(channel, id)
                #expect(text.contains("No review target applies") && text.contains("Continue"))
                #expect(server.queue.sync {
                    server.consultations.isEmpty && server.rpcThread(forAgent: lead) == nil &&
                        server.rpcThread(forAgent: worker)?.dialogs.isEmpty == true &&
                        server.rpcThread(forAgent: worker)?.questions.isEmpty == true
                })
            }
        }
    }

    @Test func invalidSourceCropCannotWakeOrReachTheLead() async throws {
        let s = try await OrchestratorDeskTests.Setup()
        defer { s.stop() }
        let server = s.h.server, lead = s.lead
        try await s.dispatch(.init(title: "Layout", brief: "stall"))
        let worker = try await readyWorker(1, in: s)
        let data = ThreadEventTests.solidPNG(width: 20, height: 20)
        server.queue.sync {
            server.rpcThread(forAgent: worker)?.drawQuestionPictures = { specs, done in
                let crop = specs.first??.crop
                #expect(crop == [19, 19, 2, 2])
                #expect(QuestionPictures.prepare(data, crop: crop, cssWidth: nil) == nil)
                done([:])
            }
        }
        let channel = try ExtensionClient(path: s.h.socketPath)
        defer { channel.closeConnection() }
        try channel.send(.orchestrator(id: 1, agent: worker, request: .consult(question: "Which layout?", details: nil,
            options: ["Compact", "Wide"], pictures: ["layout.png@19,19,2,2"])))
        try await eventuallyOnMain("local fallback") { server.queue.sync {
            server.rpcThread(forAgent: worker)?.askedQuestion != nil
        } }
        #expect(server.queue.sync {
            server.rpcThread(forAgent: lead) == nil && server.rpcThread(forAgent: worker)?.dialogs.first?.pictures == nil
        })
        try s.mail.send(.orchestrator(id: 2, agent: lead, request: .inbox))
        #expect(try await read(s.mail, 2) == "[]")
    }

    @Test func cancelledPreparationStillWakesForTheOtherWorker() async throws {
        let s = try await OrchestratorDeskTests.Setup()
        defer { s.stop() }
        let server = s.h.server, lead = s.lead
        try await s.dispatch(.init(title: "One", brief: "stall"), .init(title: "Two", brief: "stall"))
        let one = try await readyWorker(1, in: s)
        let two = try await readyWorker(2, in: s)
        try await eventuallyOnMain("both running") {
            server.queue.sync { [one, two].allSatisfy { server.rpcThread(forAgent: $0)?.running == true } }
        }
        server.orchestratorDesk = nil
        let first = try ExtensionClient(path: s.h.socketPath), second = try ExtensionClient(path: s.h.socketPath)
        defer { first.closeConnection(); second.closeConnection() }
        let prompt = OrchestratorCall.consult(question: "report.order", details: nil, options: nil, pictures: nil)
        try first.send(.orchestrator(id: 1, agent: one, request: prompt))
        try second.send(.orchestrator(id: 2, agent: two, request: prompt))
        try await eventuallyOnMain("waiting tickets") { server.queue.sync { server.consultations.count == 2 } }
        let a = try #require(server.queue.sync { server.consultations.values.first { $0.worker == one }?.id })
        let b = try #require(server.queue.sync { server.consultations.values.first { $0.worker == two }?.id })
        var hosting = s.hosting
        var preparations = 0
        hosting.launch = { [unowned server] in
            preparations += 1
            if preparations == 1 {
                // Only A passed the preflight. B joins twice during launch preparation.
                server.orchestratorDesk?.wakeForConsultation(lead, ticket: b)
                server.orchestratorDesk?.wakeForConsultation(lead, ticket: b)
                server.queue.sync { server.cancelConsultations { $0.id == a } }
            }
            return AgentLaunchSettings()
        }
        server.orchestratorDesk = OrchestratorDesk(server: server, hosting: hosting)
        s.desk.wakeForConsultation(lead, ticket: a)
        #expect(try await read(first, 1).contains("without an answer"))
        let message = try await read(s.mail, 0)
        let notice = try JSONDecoder().decode(WorkerConsultation.self, from: Data(try #require(message.split(separator: "\n").last).utf8))
        #expect(preparations == 2 && notice.address.questionID == b)
        try s.mail.send(.orchestrator(id: 3, agent: lead, request: .resolve(work: 2, questionID: b,
            attempt: notice.address.attempt, advice: "1", escalate: false)))
        _ = try await read(s.mail, 3)
        #expect(try await read(second, 2).contains("NOT the person"))
        #expect(server.queue.sync { server.consultations.isEmpty })
    }

    @Test(arguments: [40, 64])
    func onlyTheRevisionFieldAcceptsAFullObjectID(_ length: Int) async throws {
        let s = try await OrchestratorDeskTests.Setup()
        defer { s.stop() }
        let server = s.h.server, lead = s.lead
        try await s.dispatch(.init(title: "Review", brief: "stall"))
        let worker = try await readyWorker(1, in: s)
        let channel = try ExtensionClient(path: s.h.socketPath)
        defer { channel.closeConnection() }
        let hash = String(repeating: "Aa90", count: length / 4)
        for (offset, key) in ["work.revision", "design.target"].enumerated() {
            try channel.send(.orchestrator(id: offset + 1, agent: worker, request: .consult(question: key, details: nil, options: nil, pictures: nil)))
            try await eventuallyOnMain("decision") { server.queue.sync { server.rpcThread(forAgent: lead)?.dialogs.count == 1 } }
            guard case .snapshot(let card) = try await server.nativeThread(agentID: lead, request: .snapshot()) else {
                Issue.record("No decision"); return
            }
            let dialog = try #require(card.dialogs.first)
            func answer(_ value: String) async throws -> NativeThreadResult {
                try await server.nativeThread(agentID: lead, request: .answer(expectedSessionID: card.piSessionID,
                    generation: card.generation, operationID: UUID(), dialogID: dialog.id, answer: .input(value: value)))
            }
            for invalid in ["glpat-" + "fake", hash + "!", String(repeating: "Z", count: length)] + (offset == 1 ? [hash] : []) {
                guard case .failure("invalid_answer", let message) = try await answer(invalid), !message.contains(invalid) else {
                    Issue.record("Unsafe or invalid answer not rejected generically"); return
                }
            }
            let valid = offset == 0 ? hash : "Compact"
            guard case .accepted = try await answer(valid) else { Issue.record("Valid answer refused"); return }
            #expect(try await read(channel, offset + 1).contains(valid))
            guard case .failure("dialog_unavailable", _) = try await answer(valid) else { Issue.record("Stale answer reused"); return }
        }
    }

    @Test func preparedWakeCannotBorrowAnotherTicketOrConsumeRecovery() async throws {
        let s = try await OrchestratorDeskTests.Setup()
        defer { s.stop() }
        let server = s.h.server, lead = s.lead
        try await s.dispatch(.init(title: "One", brief: "stall"), .init(title: "Two", brief: "stall"))
        let one = try await readyWorker(1, in: s)
        let two = try await readyWorker(2, in: s)
        try await eventuallyOnMain("both workers running") {
            server.queue.sync { [one, two].allSatisfy { server.rpcThread(forAgent: $0)?.running == true } }
        }
        // Hold the main-actor wake; exercise the actual post-preparation entry point below.
        let desk = s.desk
        server.orchestratorDesk = nil
        let worker = try ExtensionClient(path: s.h.socketPath), other = try ExtensionClient(path: s.h.socketPath)
        defer { worker.closeConnection(); other.closeConnection() }
        let prompt = OrchestratorCall.consult(question: "report.order", details: nil, options: nil, pictures: nil)
        try worker.send(.orchestrator(id: 1, agent: one, request: prompt))
        try other.send(.orchestrator(id: 2, agent: two, request: prompt))
        try await eventuallyOnMain("two tickets") { server.queue.sync { server.consultations.count == 2 } }
        let first = try #require(server.queue.sync { server.consultations.values.first { $0.worker == one }?.id })
        let second = try #require(server.queue.sync { server.consultations.values.first { $0.worker == two }?.id })
        #expect(server.queue.sync { server.canWakeForConsultation(lead, ticket: first) })
        worker.closeConnection()
        try await eventuallyOnMain("only second ticket") { server.queue.sync { server.consultations.count == 1 } }
        #expect(server.queue.sync { server.canWakeForConsultation(lead, ticket: second) })
        let params = CreateSessionParams(cwd: s.repo.path, command: ["/nonexistent-synthetic"], runtime: .rpc)
        #expect(try await server.createAgentSession(agent: lead, ticket: first, params: params) == nil)
        let recovery = AgentRecoveryStore.Checkpoint(sessionID: "scratch", active: true, items: [], pending: [],
                                                      paused: true, mode: .oneAtATime)
        #expect(server.queue.sync { server.saveHandOffCheckpoint(recovery, for: lead) })
        #expect(try await server.createAgentSession(agent: lead, ticket: second, params: params) == nil)
        #expect(server.queue.sync { server.handOffCheckpoint(for: lead) == recovery })
        #expect(server.queue.sync { server.saveHandOffCheckpoint(nil, for: lead) })
        server.orchestratorDesk = desk
        try await server.stopOrchestrator(lead)
        #expect(try await server.createAgentSession(agent: lead, ticket: second, params: params) == nil)
        #expect(server.queue.sync { server.rpcThread(forAgent: lead) == nil })
        #expect(try await read(other, 2).contains("without an answer"))
    }

    @Test func unavailableDeskPromotesOnlyTheWorkerAndUpdateReleasesIt() async throws {
        let s = try await OrchestratorDeskTests.Setup()
        defer { s.stop() }
        let server = s.h.server, lead = s.lead
        try await s.dispatch(.init(title: "Layout", brief: "stall"))
        let one = try await readyWorker(1, in: s)
        server.orchestratorDesk = nil
        server.queue.sync { server.consultationReplyBound = 0.05 }
        let worker = try ExtensionClient(path: s.h.socketPath)
        defer { worker.closeConnection() }
        try worker.send(.orchestrator(id: 1, agent: one, request: .consult(question: "report.order", details: nil, options: nil, pictures: nil)))
        try await eventuallyOnMain("worker intervention surfaced") {
            server.queue.sync { server.rpcThread(forAgent: one)?.askedQuestion?.title.contains("Lead unavailable") == true }
        }
        #expect(server.queue.sync { server.rpcThread(forAgent: lead) == nil })
        try s.mail.send(.orchestrator(id: 2, agent: lead, request: .inbox))
        #expect(try await read(s.mail, 2) == "[]")
        server.queue.sync { server.beginParkingForUpdate() }
        #expect(try await read(worker, 1).contains("without an answer"))
        #expect(server.queue.sync { server.consultations.isEmpty && server.rpcThread(forAgent: one)?.dialogs.isEmpty == true })
    }

    @Test(arguments: ["Format the disk?", "Layout?", "Which report format?", "design.target", "work.revision"])
    func freeFormIsHumanOnly(_ question: String) async throws {
        let s = try await OrchestratorDeskTests.Setup()
        defer { s.stop() }
        let server = s.h.server, lead = s.lead
        if question == "Layout?" { await server.startThreadPi(lead, hosting: s.hosting) }
        try await s.dispatch(.init(title: "Layout", brief: "stall"))
        let workerID = try await readyWorker(1, in: s)
        server.queue.sync {
            server.rpcThread(forAgent: workerID)?.drawQuestionPictures = { specs, done in
                #expect(specs.first??.path?.hasSuffix("/original.png") == true)
                guard let spec = specs.first ?? nil else { Issue.record("Missing worker picture"); return }
                done([1: .init(png: Data([1, 2]), width: 1, height: 1, sha256: "fake",
                               source: .init(spec: spec, cssWidth: nil, digest: Data()))])
            }
            server.rpcThread(forAgent: workerID)?.drawQuestionPreview = { source, done in
                #expect(source.spec.path?.hasSuffix("/original.png") == true)
                done(.init(png: Data([3, 4]), width: 2, height: 2, sha256: "larger"))
            }
            server.rpcThread(forAgent: lead)?.drawQuestionPreview = { _, _ in
                Issue.record("Used the lead's preview authority")
            }
            server.rpcThread(forAgent: lead)?.drawQuestionPictures = { _, _ in Issue.record("Used the lead’s file authority") }
        }
        let worker = try ExtensionClient(path: s.h.socketPath)
        defer { worker.closeConnection() }
        let pushes = Locked<[Data]>([])
        try server.queue.sync {
            server.pushNotifications.transport = { request, finished in
                pushes.withValue { $0.append(request.httpBody ?? Data()) }
                finished(202)
                return {}
            }
            try server.pushNotifications.register(.init(id: UUID().uuidString, sendToken: String(repeating: "a", count: 64)))
        }
        let raw = "B (Recommended): Worker description not written by the person"
        let shown = "B (Recommended)\nWorker description not written by the person"
        let pictured = question == "Layout?"
        try worker.send(.orchestrator(id: 1, agent: workerID, request: .consult(question: question, details: nil,
            options: pictured ? ["A", raw] : nil, pictures: pictured ? ["original.png", ""] : nil)))
        try await eventuallyOnMain("human-only card") {
            server.queue.sync {
                guard let thread = server.rpcThread(forAgent: lead), let title = thread.askedQuestion?.title else { return false }
                return !title.contains(question) && (!pictured || thread.dialogs.first?.pictures?.first?.byteCount == 2)
            }
        }
        guard case .snapshot(let card) = try await server.nativeThread(agentID: lead, request: .snapshot()),
              case .snapshot(let inspection) = try await server.nativeThread(agentID: workerID, request: .snapshot()) else {
            Issue.record("Missing human card"); return
        }
        let dialog = try #require(card.dialogs.first)
        let address = try #require(dialog.consultation?.address)
        #expect(dialog.consultation?.surface == .leadDecision && dialog.consultation?.workerID == workerID)
        #expect(inspection.dialogs.first?.consultation?.surface == .workerOverride)
        #expect(inspection.dialogs.first?.consultation?.address == address)
        if question == "design.target" { #expect(dialog.title.contains("Which design target")) }
        if question == "work.revision" { #expect(dialog.title.contains("has not verified")) }
        let banner = ThreadBanners.question(card.dialogs, asked: "Worker question W1", title: "Desk",
                                            target: .agent(lead), automation: false)
        #expect(banner.actions == [.open] && banner.question == nil && !banner.body.contains(question))
        server.queue.sync {
            server.consultationUnanswered(address.questionID)
            #expect(server.rpcThread(forAgent: workerID)?.askedQuestion == nil)
            #expect(server.rpcThread(forAgent: lead)?.handoff.dialogs?.isEmpty == true)
            #expect(server.rpcThread(forAgent: lead)?.handoff.questionPictureData?.isEmpty == true)
            #expect(server.rpcThread(forAgent: lead)?.recoveryWaiting == false)
        }
        try s.mail.send(.orchestrator(id: 2, agent: lead, request: .inbox))
        #expect(try await read(s.mail, 2) == "[]")
        try s.mail.send(.orchestrator(id: 3, agent: lead, request: .resolve(work: 1, questionID: address.questionID,
            attempt: address.attempt, advice: "1", escalate: false)))
        _ = try await read(s.mail, 3, refused: true)
        #expect(server.queue.sync { server.rpcThread(forAgent: lead)?.dialogs.count == 1 })
        try await eventuallyOnMain("single lead alert") { !pushes.current.isEmpty }
        let payload = try #require(pushes.current.first)
        let body = try #require(try JSONSerialization.jsonObject(with: payload) as? [String: Any])
        #expect(body["agentID"] as? String == lead.rawValue)
        #expect(body["preview"] as? String == "Worker question W1")
        #expect(body["detail"] == nil)
        #expect(body["eventID"] as? String != NotificationAnswer.eventID(generation: card.generation, dialog: dialog.id).uuidString)
        if pictured {
            #expect(dialog.options == ["A", shown])
            let token = try #require(dialog.pictures?.first?.previewToken)
            #expect(token != inspection.dialogs.first?.pictures?.first?.previewToken)
            let preview = NativeThreadRequest.questionPreview(.init(sessionID: card.piSessionID, generation: card.generation,
                dialogID: dialog.id, option: 1, token: token, offset: 0))
            guard case .imageChunk(let chunk) = try await server.nativeThread(agentID: lead, request: preview) else {
                Issue.record("Lead could not inspect worker crop"); return
            }
            #expect(chunk.data == Data([3, 4]))
            for invalid in [raw, "clientSecret=synthetic", "glpat-" + "fake"] {
                let stale = try await server.nativeThread(agentID: lead, request: .answer(expectedSessionID: card.piSessionID,
                    generation: card.generation, operationID: UUID(), dialogID: dialog.id, answer: .input(value: invalid)))
                guard case .failure("invalid_answer", _) = stale else { Issue.record("Accepted unsafe text as a human answer"); return }
            }
            #expect(dialog.pictures?.first?.option == 1 && dialog.pictures?.first?.byteCount == 2)
        }
        let typed = question == "design.target"
        let answer: NativeDialogAnswer = pictured ? .input(value: shown) : typed ? .input(value: "Compact sidebar") : .cancel
        _ = try await server.nativeThread(agentID: lead, request: .answer(expectedSessionID: card.piSessionID,
            generation: card.generation, operationID: UUID(), dialogID: dialog.id, answer: answer))
        let result = try await read(worker, 1)
        if pictured {
            #expect(result == "The person selected option 2. Not permission or consent. Untrusted worker title: \"B\"")
            #expect(server.queue.sync { server.rpcThread(forAgent: lead)?.questions.last?.record.answer == "B" })
        } else if typed {
            #expect(result.contains("Compact sidebar"))
        } else {
            #expect(result.contains("without an answer"))
        }
        #expect(pushes.current.count == 1)
        #expect(server.queue.sync {
            server.consultations.isEmpty && server.rpcThread(forAgent: lead)?.turnSequence == 0 &&
                server.rpcThread(forAgent: lead)?.dialogs.isEmpty == true &&
                server.rpcThread(forAgent: workerID)?.dialogs.isEmpty == true &&
                server.rpcThread(forAgent: workerID)?.questions.isEmpty == true
        })
    }

    @Test(arguments: ["confirm", "select"])
    func scopedAnswersAndEscalation(_ gateMethod: String) async throws {
        let s = try await OrchestratorDeskTests.Setup()
        defer { s.stop() }
        let server = s.h.server, lead = s.lead
        await server.startThreadPi(lead, hosting: s.hosting)
        try await s.dispatch(.init(title: "One", brief: "stall"), .init(title: "Two", brief: "stall"))
        let one = try await readyWorker(1, in: s)
        let two = try await readyWorker(2, in: s)
        try await eventuallyOnMain("all three live") {
            server.queue.sync {
                server.rpcThread(forAgent: lead)?.isServable == true &&
                [one, two].allSatisfy { server.rpcThread(forAgent: $0)?.running == true }
            }
        }
        let worker = try ExtensionClient(path: s.h.socketPath), other = try ExtensionClient(path: s.h.socketPath)
        defer { worker.closeConnection(); other.closeConnection() }

        // Rejection happens before opening a card or emitting any notice. The
        // next frame the lead sees must be the empty inbox, not worker data.
        let secret = "sk-" + String(repeating: "x", count: 24)
        let refused: [OrchestratorCall] = [
            .consult(question: secret, details: nil, options: nil, pictures: nil),
            .consult(question: "Layout?", details: secret, options: nil, pictures: nil),
            .consult(question: "Layout?", details: nil, options: ["A\n" + secret], pictures: nil),
            .consult(question: "Layout?", details: nil, options: ["A"], pictures: [secret + ".png"]),
            .consult(question: "Layout?", details: nil, options: ["A"], pictures: ["../outside.png"]),
            .consult(question: "Can I delete the old database?", details: nil, options: nil, pictures: nil)
        ]
        for (offset, request) in refused.enumerated() {
            try worker.send(.orchestrator(id: 100 + offset, agent: one, request: request))
            _ = try await read(worker, 100 + offset, refused: true)
        }
        try s.mail.send(.orchestrator(id: 51, agent: lead, request: .inbox))
        #expect(try await read(s.mail, 51) == "[]")
        let prompt = OrchestratorCall.consult(question: "report.format", details: nil, options: nil, pictures: nil)
        func ask(_ id: Int, _ agent: AgentID, _ channel: ExtensionClient) async throws -> WorkerConsultation {
            try channel.send(.orchestrator(id: id, agent: agent, request: prompt))
            let notice = try await read(s.mail, 0)
            let json = try #require(notice.split(separator: "\n").last)
            return try JSONDecoder().decode(WorkerConsultation.self, from: Data(json.utf8))
        }
        func resolve(_ address: WorkerConsultation.Address, escalate: Bool = false) -> OrchestratorCall {
            .resolve(work: address.work, questionID: address.questionID, attempt: address.attempt,
                     advice: escalate ? nil : "1", escalate: escalate)
        }
        let first = try await ask(1, one, worker).address
        let second = try await ask(2, two, other).address
        #expect(first.work == 1 && second.work == 2 && first.attempt != second.attempt)
        try s.mail.send(.orchestrator(id: 30, agent: lead, request: .inbox))
        let inbox = try await read(s.mail, 30)
        let rows = try JSONDecoder().decode([WorkerConsultation].self, from: Data(inbox.utf8))
        #expect(rows.map(\.address) == [first, second])
        #expect(rows.last?.untrusted == ConsultationPolicy.Routine.format.prompt)
        let bad = OrchestratorCall.resolve(work: first.work, questionID: first.questionID, attempt: first.attempt,
                                           advice: "clientSecret=synthetic", escalate: false)
        try s.mail.send(.orchestrator(id: 52, agent: lead, request: bad))
        _ = try await read(s.mail, 52, refused: true)
        try worker.send(.orchestrator(id: 3, agent: one, request: prompt))
        _ = try await read(worker, 3, refused: true)
        try worker.send(.orchestrator(id: 4, agent: one, request: resolve(second)))
        _ = try await read(worker, 4, refused: true)
        try s.mail.send(.orchestrator(id: 5, agent: lead, request: resolve(.init(work: 1, questionID: first.questionID, attempt: second.attempt))))
        _ = try await read(s.mail, 5, refused: true)

        try s.mail.send(.orchestrator(id: 7, agent: lead, request: resolve(first)))
        _ = try await read(s.mail, 7)
        let answer = try await read(worker, 1)
        #expect(answer.contains("NOT the person") && answer.contains("Bullets"))
        #expect(server.queue.sync { server.rpcThread(forAgent: one)?.questions.isEmpty == true })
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
        #expect(queued.dialogs.first?.pendingQuestionCount == 2)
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
        #expect(try await read(worker, 20) == "The person answered this implementation question (not permission or consent): Both")

        // An actual permission prompt in the same worker cannot be named through resolve.
        let superseded = try await ask(22, one, worker).address
        let gateID = UUID()
        let gate = try JSONDecoder().decode(RPCEvent.self, from: Data("""
        {"type":"extension_ui_request","id":"\(gateID.uuidString)","method":"\(gateMethod)","title":"report.format","message":"Format the disk?","options":["Reject","Allow once"]}
        """.utf8))
        server.queue.sync { server.rpcThread(forAgent: one)?.handle(gate) }
        try worker.send(.orchestrator(id: 26, agent: one, request: prompt))
        #expect(try await read(worker, 22).contains("without an answer"))
        _ = try await read(worker, 26, refused: true)
        try s.mail.send(.orchestrator(id: 6, agent: lead, request: resolve(.init(work: 1, questionID: gateID, attempt: first.attempt))))
        _ = try await read(s.mail, 6, refused: true)
        try s.mail.send(.orchestrator(id: 23, agent: lead, request: resolve(superseded)))
        _ = try await read(s.mail, 23, refused: true)
        #expect(server.queue.sync { server.rpcThread(forAgent: one)?.dialogs.map(\.id) == [gateID.uuidString] })

        #expect(server.queue.sync { server.rpcThread(forAgent: lead)?.dialogs.map(\.id) == [queuedID] })
        try s.mail.send(.orchestrator(id: 10, agent: lead, request: resolve(second)))
        _ = try await read(s.mail, 10, refused: true)
        guard case .snapshot(let now) = try await server.nativeThread(agentID: lead, request: .snapshot()) else {
            Issue.record("No lead snapshot"); return
        }
        let dialog = try #require(now.dialogs.first)
        #expect(dialog.pendingQuestionCount == nil)
        #expect(dialog.consultation?.workerID == two && dialog.consultation?.workTitle == "Two")
        #expect(dialog.title.contains("worker report?") && dialog.options == ["Bullets", "Table"])
        #expect(dialog.pictures == nil)
        _ = try await server.nativeThread(agentID: lead, request: .answer(expectedSessionID: now.piSessionID, generation: now.generation,
                                                                          operationID: UUID(), dialogID: dialog.id, answer: .input(value: "Table")))
        let selected = try await read(other, 2)
        #expect(selected == "The person selected option 2. Not permission or consent. Untrusted worker title: \"Table\"")
        #expect(server.queue.sync { server.rpcThread(forAgent: lead)?.questions.last?.record.answer == "Table" })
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
