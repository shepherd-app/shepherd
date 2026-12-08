import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

@Suite("Project coordination through native tools", .integrationTimeLimit)
struct ProjectCoordinationTests {
    typealias Rig = ProjectRuntimeTests.Rig

    @Test func invalidNativeTextNeverCommitsAReceiptOrReservesAWorker() async throws {
        let rig = try Rig(); defer { rig.stop() }
        let p = try await rig.create(), space = try #require(p.linkedSpaces.first?.spaceID)
        for text in [" \n\t", String(repeating: "😀", count: 6000)] {
            await #expect(throws: ProjectValidationError.self) { try await rig.perform(p.id, .message(operationID: UUID(), text: text)) }
            await #expect(throws: ProjectValidationError.self) { try await rig.perform(p.id, .assign(operationID: UUID(), spaceID: space, title: "Task", prompt: text)) }
        }
        await #expect(throws: ProjectValidationError.self) { try await rig.perform(p.id, .assign(operationID: UUID(), spaceID: space, title: " \n", prompt: "valid")) }
        #expect(rig.host.server.state.projects.first == p)
        #expect(rig.agents.current.isEmpty)
    }

    @Test func aFailedHeldLaunchAcknowledgesPauseAndDoesNotStrandResume() async throws {
        let rig = try Rig(); defer { rig.stop() }
        let pending = Locked<(@Sendable (Result<AgentID, Error>) -> Void)?>(nil)
        rig.host.server.onProjectRuntimeLaunch = { _, done in pending.withValue { $0 = done } }
        let p = try await rig.create(), space = try #require(p.linkedSpaces.first?.spaceID)
        _ = try await rig.perform(p.id, .assign(operationID: UUID(), spaceID: space, title: "Held", prompt: "hello"))
        try await eventually("launch held") { pending.current != nil }
        _ = try await rig.perform(p.id, .pause)
        #expect(rig.host.server.state.projects.first?.interruptPending == true)
        pending.current?(.failure(WireError("launch refused after pause")))
        try await eventually("failed launch acknowledged") { rig.host.server.state.projects.first?.interruptPending == false }
        let resumed = try await rig.perform(p.id, .resume)
        #expect(!resumed.paused && resumed.tasks.first?.phase == .failed)
        #expect(await rig.host.server.listSessions().isEmpty)
    }

    @Test func pauseDuringSecondPromptPreparationRetainsItAndRestartNeverReplaysUnknownDelivery() async throws {
        let rig = try Rig()
        let p = try await rig.create()
        let first = try await rig.perform(p.id, .message(operationID: UUID(), text: "first"))
        let coordinator = try #require(first.coordinatorAgentID)
        try await eventually("first consumed") { rig.host.server.state.projects.first?.messages.first?.phase == .delivered }
        let pi = try #require(rig.agents.current[coordinator])
        _ = try await pi.snapshot("first settled") { !$0.running }
        let preparation = Locked<(() -> Void)?>(nil)
        try await rig.host.server.enqueue { rig.host.server.rpcThread(forAgent: coordinator)?.beforePrompt = { done in preparation.withValue { $0 = done } } }
        let operation = UUID()
        _ = try await rig.perform(p.id, .message(operationID: operation, text: "second"))
        try await eventually("second preparation held") { preparation.current != nil }
        #expect(pi.stdin("prompt").count == 1)
        #expect(rig.host.server.state.projects.first?.messages.last?.phase == .delivering)
        _ = try await rig.perform(p.id, .pause)
        try await eventually("unsent message durably queued and interruption acknowledged") {
            let p = rig.host.server.state.projects.first
            return p?.messages.last?.phase == .queued && p?.interruptPending == false
        }
        #expect(rig.host.server.state.projects.first?.messages.last?.id == operation)
        #expect(rig.host.server.state.projects.first?.messages.last?.failureDetail == nil)
        try await rig.host.server.enqueue {
            rig.host.server.rpcThread(forAgent: coordinator)?.beforePrompt = nil
            preparation.current?()
        }
        _ = try await rig.perform(p.id, .resume)
        try await eventually("second actually consumed once") { pi.stdin("prompt").count == 2 && rig.host.server.state.projects.first?.messages.last?.phase == .delivered }
        _ = try await rig.perform(p.id, .message(operationID: operation, text: "retry cannot replace payload"))
        #expect(pi.stdin("prompt").count == 2)
        _ = try await pi.snapshot("second settled") { !$0.running }
        preparation.withValue { $0 = nil }
        try await rig.host.server.enqueue { rig.host.server.rpcThread(forAgent: coordinator)?.beforePrompt = { done in preparation.withValue { $0 = done } } }
        _ = try await rig.perform(p.id, .message(operationID: UUID(), text: "third outcome unknown"))
        try await eventually("third preparation held") { preparation.current != nil }
        rig.host.server.onProjectRuntimeLaunch = nil; rig.host.stop(keepFiles: true)
        let restarted = try Rig(dir: rig.host.dir); defer { restarted.stop() }
        #expect(restarted.host.server.state.projects.first?.messages.last?.phase == .unknown)
        #expect(restarted.host.server.state.projects.first?.messages.last?.failureDetail == nil)
        #expect(restarted.host.server.state.projects.first?.paused == false)
        #expect(await restarted.host.server.listSessions().isEmpty)
    }

    @Test func authenticatedCoordinatorToolsDispatchAllFourAtOnceAndWakeFromActualResultsOnce() async throws {
        let rig = try Rig(); defer { rig.stop() }
        rig.host.useRealPeerCheck()
        let p = try await rig.create()
        let commands: [[String: Any]] = (0..<4).map { i in ["assign": ["operationID": UUID().uuidString, "spaceID": "$linked", "title": "Task \(i)", "prompt": "slow"]] }
        let text = "project-tools " + String(decoding: try JSONSerialization.data(withJSONObject: commands), as: UTF8.self)
        let sent = try await rig.perform(p.id, .message(operationID: UUID(), text: text)), coordinator = try #require(sent.coordinatorAgentID)
        try await eventually("model tools reserved all four") {
            let tasks = rig.host.server.state.projects.first?.tasks ?? []
            return tasks.count == 4 && tasks.allSatisfy { $0.phase.occupiesSlot }
        }
        let first = try #require(rig.host.server.state.projects.first?.tasks.first)
        // A reserved task's worker launches after its reservation is saved: wait for the process, not just the phase.
        try await eventually("the first worker launched") { rig.agents.current[first.workerAgentID] != nil }
        let worker = try #require(rig.agents.current[first.workerAgentID])
        worker.release(1); worker.release(2)
        try await eventually("native result wakes coordinator") {
            rig.host.server.state.projects.first?.messages.contains { $0.source?.taskID == first.id && $0.source?.kind == .settled && $0.phase == .delivered } == true
        }
        let receipt = try #require(rig.host.server.state.projects.first?.messages.first { $0.source?.taskID == first.id })
        #expect(receipt.text.contains("Hello") && receipt.text.contains("Native content:") && receipt.text.contains(first.workerAgentID.rawValue))
        try await rig.host.server.enqueue { rig.host.server.projectWorkerSettled(agentID: first.workerAgentID) }
        #expect(rig.host.server.state.projects.first?.messages.filter { $0.source?.taskID == first.id && $0.source?.kind == .settled }.count == 1)
        let c = try #require(rig.agents.current[coordinator])
        #expect(c.stdin("prompt").contains { ($0["message"] as? String)?.contains("Worker event") == true })
        // The event goes marked as the owner's (its line comes off in pi); the person's own message went as it was.
        let prompts = c.stdin("prompt").compactMap { $0["message"] as? String }
        #expect(prompts.filter { $0.contains("Worker event") }.allSatisfy { projectInputMark($0) == NativeProjectInput(kind: .event) })
        #expect(prompts.first == text)
    }

    /// The coordinator resolves a task during the same turn its worker settled in: the settled event queued meanwhile is spent, not
    /// delivered as a second turn that could only say "already handled".
    @Test func aSettledEventForATaskTheCoordinatorAlreadyResolvedIsSpentWithoutAnotherTurn() async throws {
        let rig = try Rig(); defer { rig.stop() }
        let p = try await rig.create()
        let folder = rig.host.dir.appendingPathComponent("logical-projects/\(p.id.rawValue)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let script: [String: Any] = ["prompts": ["run it": [
            ["owner": ["project_assign": ["title": "Quick", "prompt": "hello"]]],
            ["wait": "go", "timeout": 60],
            ["owner": ["project_resolve": ["title": "Quick"]]],
            ["text": "Resolved."]]]]
        try JSONSerialization.data(withJSONObject: script).write(to: folder.appendingPathComponent("project-script.json"))
        let sent = try await rig.perform(p.id, .message(operationID: UUID(), text: "run it"))
        let coordinator = try #require(sent.coordinatorAgentID)
        try await eventually("the worker settled while the coordinator's turn is still open") {
            guard let p = rig.host.server.state.projects.first else { return false }
            return p.tasks.first?.phase == .settled && p.messages.contains { $0.source?.kind == .settled && $0.phase == .queued }
        }
        try Data().write(to: folder.appendingPathComponent("go"))
        try await eventually("the event is spent once its task is resolved") {
            guard let p = rig.host.server.state.projects.first else { return false }
            return p.tasks.first?.phase == .resolved && p.messages.contains { $0.source?.kind == .settled && $0.phase == .delivered }
        }
        let pi = try #require(rig.agents.current[coordinator])
        _ = try await pi.snapshot("coordinator idle") { !$0.running }
        #expect(pi.stdin("prompt").count == 1, "no second turn for an event about a task it already resolved")
        #expect(rig.host.server.state.projects.first?.messages.allSatisfy { $0.phase == .delivered } == true)
    }

    /// The coordinator reads a settled task's result while its own turn is still open and leaves the task unresolved: the
    /// settled event queued meanwhile tells it nothing new, so it is spent rather than delivered as "already verified".
    @Test func aSettledEventWhoseResultTheCoordinatorAlreadyReadIsSpentWithoutAnotherTurn() async throws {
        let rig = try Rig(); defer { rig.stop() }
        let p = try await rig.create()
        let folder = rig.host.dir.appendingPathComponent("logical-projects/\(p.id.rawValue)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let script: [String: Any] = ["prompts": ["run it": [
            ["owner": ["project_assign": ["title": "Quick", "prompt": "hello"]]],
            ["wait": "go", "timeout": 60],
            ["text": "Read it."]]]]
        try JSONSerialization.data(withJSONObject: script).write(to: folder.appendingPathComponent("project-script.json"))
        let sent = try await rig.perform(p.id, .message(operationID: UUID(), text: "run it"))
        let coordinator = try #require(sent.coordinatorAgentID)
        try await eventually("the worker settled while the coordinator's turn is still open") {
            guard let p = rig.host.server.state.projects.first else { return false }
            return p.tasks.first?.phase == .settled && p.messages.contains { $0.source?.kind == .settled && $0.phase == .queued }
        }
        let current = try #require(rig.host.server.state.projects.first), task = try #require(current.tasks.first)
        var grant = try await rig.host.server.projectWorkerReadGrant(p.id); grant.caller = coordinator
        let read = try await rig.host.server.readProjectHistory(current, request: .result(taskID: task.id, operationID: task.operationID, offset: 0, sha256: nil), grant: grant)
        #expect([.complete, .incomplete].contains(read.resultPage?.availability))
        try Data().write(to: folder.appendingPathComponent("go"))
        try await eventually("the event is spent, the task left settled") {
            guard let p = rig.host.server.state.projects.first else { return false }
            return p.tasks.first?.phase == .settled && p.messages.contains { $0.source?.kind == .settled && $0.phase == .delivered }
        }
        let pi = try #require(rig.agents.current[coordinator])
        _ = try await pi.snapshot("coordinator idle") { !$0.running }
        #expect(pi.stdin("prompt").count == 1, "no second turn for a result it already read")
    }

    @Test func nativeQuestionAndSettledReceiptsReachTheCoordinatorAndTypedFollowupReusesItsWorker() async throws {
        let rig = try Rig(); defer { rig.stop() }
        rig.host.useRealPeerCheck()
        let p = try await rig.create()
        func tool(_ action: [String: Any]) async throws {
            let text = "project-tools " + String(decoding: try JSONSerialization.data(withJSONObject: [action]), as: UTF8.self)
            _ = try await rig.perform(p.id, .message(operationID: UUID(), text: text))
        }
        try await tool(["assign": ["operationID": UUID().uuidString, "spaceID": "$linked", "title": "Question", "prompt": "ask"]])
        try await eventually("native question card and wake") {
            rig.host.server.state.projects.first?.messages.contains { $0.source?.kind == .question && $0.phase == .delivered } == true
        }
        let task = try #require(rig.host.server.state.projects.first?.tasks.first)
        let worker = try #require(rig.agents.current[task.workerAgentID])
        let asked = try await worker.snapshot("native question remains open") { !$0.dialogs.isEmpty }
        let answer = NativeThreadRequest.answer(expectedSessionID: asked.piSessionID, generation: asked.generation, operationID: UUID(), dialogID: "uuid-2", answer: .confirm(value: true))
        let revision = try #require(rig.host.server.state.projects.first?.revision)
        #expect(try await rig.host.server.answerProjectQuestion(p.id, expectedRevision: revision, taskID: task.id, request: answer).failureCode == nil)
        #expect(try await worker.request(answer).failureCode == nil, "Native retry replays its receipt, not the answer")
        _ = try await worker.waitForStdin("extension_ui_response")
        #expect(worker.stdin("extension_ui_response").count == 1)
        try await eventually("settled answer wake") { rig.host.server.state.projects.first?.messages.contains { $0.source?.kind == .settled && $0.phase == .delivered } == true }
        // The answer went straight to the worker; the coordinator learns it from the owner's own line, outside the quoted worker data.
        let settled = try #require(rig.host.server.state.projects.first?.messages.first { $0.source?.kind == .settled })
        let quoted = try #require(settled.text.range(of: "\nNative content:"))
        let recorded = try #require(settled.text.range(of: "The person answered on the question card (recorded by Shepherd, not worker content): "))
        #expect(recorded.upperBound <= quoted.lowerBound, "the answer is the owner's line, not inside the quoted content")
        #expect(settled.text[recorded.upperBound...].hasPrefix("\(asked.dialogs.first?.title ?? "") → Yes"), "\(settled.text)")
        try await tool(["followUp": ["taskID": task.id.rawValue, "operationID": UUID().uuidString, "text": "follow-up"]])
        try await eventually("follow-up reused native worker") { worker.stdin("prompt").count == 2 && rig.host.server.state.projects.first?.tasks.first?.phase == .settled }
        #expect(rig.agents.current.count == 2)
        try await tool(["remember": ["operationID": UUID().uuidString, "taskID": task.id.rawValue, "text": "Factual note from inspected task"]])
        try await eventually("inspectable factual memory") { rig.host.server.state.projects.first?.memory.count == 1 }
        #expect(rig.host.server.state.projects.first?.memory.first?.source.contains(task.workerAgentID.rawValue) == true)
    }

    @Test func pauseKeepsTheNativeQuestionAndBothAnswerViewsWaitForExplicitResume() async throws {
        let rig = try Rig(); defer { rig.stop() }
        let p = try await rig.create(), space = try #require(p.linkedSpaces.first?.spaceID)
        _ = try await rig.perform(p.id, .assign(operationID: UUID(), spaceID: space, title: "Question", prompt: "ask"))
        try await eventually("question persisted") { rig.host.server.state.projects.first?.tasks.first?.phase == .waiting }
        let task = try #require(rig.host.server.state.projects.first?.tasks.first)
        let worker = try #require(rig.agents.current[task.workerAgentID])
        let asked = try await worker.snapshot("original dialog") { !$0.dialogs.isEmpty }
        _ = try await rig.perform(p.id, .pause)
        try await eventually("question is a safe pause point") { rig.host.server.state.projects.first?.interruptPending == false }
        #expect(worker.stdin("abort").isEmpty)
        #expect(rig.host.server.state.projects.first?.tasks.first?.phase == .waiting)
        let paused = try await worker.snapshot("question survives pause") { !$0.dialogs.isEmpty }
        #expect(paused.dialogs.first?.id == asked.dialogs.first?.id && paused.running)
        let operation = UUID()
        let answer = NativeThreadRequest.answer(expectedSessionID: asked.piSessionID, generation: asked.generation, operationID: operation, dialogID: "uuid-2", answer: .confirm(value: true))
        #expect(try await worker.request(answer).failureCode == nil, "Ordinary answer view uses the same durable pause gate")
        #expect(rig.host.server.state.projects.first?.tasks.first?.pendingAnswer?.phase == .queued)
        let revision = try #require(rig.host.server.state.projects.first?.revision)
        #expect(try await rig.host.server.answerProjectQuestion(p.id, expectedRevision: revision, taskID: task.id, request: answer).failureCode == nil)
        #expect(worker.stdin("extension_ui_response").isEmpty)
        _ = try await rig.perform(p.id, .resume)
        try await eventually("one retained native answer and settlement") { worker.stdin("extension_ui_response").count == 1 && rig.host.server.state.projects.first?.tasks.first?.phase == .settled }
        #expect(try await worker.request(answer).failureCode == nil)
        #expect(worker.stdin("extension_ui_response").count == 1)
    }

    @Test func aQueuedPausedAnswerBecomesUnknownOnRestartAndNeverAutoResumes() async throws {
        let rig = try Rig()
        let p = try await rig.create(), space = try #require(p.linkedSpaces.first?.spaceID)
        _ = try await rig.perform(p.id, .assign(operationID: UUID(), spaceID: space, title: "Question", prompt: "ask"))
        try await eventually("question persisted") { rig.host.server.state.projects.first?.tasks.first?.phase == .waiting }
        let task = try #require(rig.host.server.state.projects.first?.tasks.first), worker = try #require(rig.agents.current[task.workerAgentID])
        let asked = try await worker.snapshot("dialog") { !$0.dialogs.isEmpty }
        _ = try await rig.perform(p.id, .pause)
        let answer = NativeThreadRequest.answer(expectedSessionID: asked.piSessionID, generation: asked.generation, operationID: UUID(), dialogID: "uuid-2", answer: .confirm(value: true))
        #expect(try await worker.request(answer).failureCode == nil)
        #expect(worker.stdin("extension_ui_response").isEmpty)
        rig.host.server.onProjectRuntimeLaunch = nil; rig.host.stop(keepFiles: true)
        let restarted = try Rig(dir: rig.host.dir); defer { restarted.stop() }
        #expect(restarted.host.server.state.projects.first?.tasks.first?.pendingAnswer?.phase == .unknown)
        #expect(restarted.host.server.state.projects.first?.paused == true)
        #expect(await restarted.host.server.listSessions().isEmpty)
    }

    @Test func aStaleQueuedAnswerIsRefusedRatherThanCreatingAReplacementDialog() async throws {
        let rig = try Rig(); defer { rig.stop() }
        let p = try await rig.create(), space = try #require(p.linkedSpaces.first?.spaceID)
        _ = try await rig.perform(p.id, .assign(operationID: UUID(), spaceID: space, title: "Question", prompt: "ask"))
        try await eventually("question persisted") { rig.host.server.state.projects.first?.tasks.first?.phase == .waiting }
        let task = try #require(rig.host.server.state.projects.first?.tasks.first), worker = try #require(rig.agents.current[task.workerAgentID])
        let asked = try await worker.snapshot("original question") { !$0.dialogs.isEmpty }
        _ = try await rig.perform(p.id, .pause)
        let answer = NativeThreadRequest.answer(expectedSessionID: asked.piSessionID, generation: asked.generation, operationID: UUID(), dialogID: "uuid-2", answer: .confirm(value: true))
        #expect(try await worker.request(answer).failureCode == nil)
        // An explicit ordinary-thread Stop closes the actual native dialog. It must not turn
        // the Project's retained confirmation into an answer to some later question.
        #expect(try await worker.request(.abort(expectedSessionID: asked.piSessionID, generation: asked.generation, operationID: UUID())).failureCode == nil)
        try await eventually("question close reconciled") { rig.host.server.state.projects.first?.interruptPending == false }
        _ = try await rig.perform(p.id, .resume)
        try await eventually("stale native answer rejected") { rig.host.server.state.projects.first?.tasks.first?.pendingAnswer?.phase == .failed }
        #expect(!worker.stdin("extension_ui_response").contains { $0["confirmed"] as? Bool == true })
    }

    @Test func coordinatorRetryAndCompactionCannotBypassAdmissionAndOrdinaryWorkerSteerStillWorks() async throws {
        let rig = try Rig(); defer { rig.stop() }
        let p = try await rig.create(), space = try #require(p.linkedSpaces.first?.spaceID)
        let sent = try await rig.perform(p.id, .message(operationID: UUID(), text: "hello")), id = try #require(sent.coordinatorAgentID)
        try await eventually("coordinator ready") { rig.agents.current[id] != nil }
        let coordinator = try #require(rig.agents.current[id])
        let snapshot = try await coordinator.snapshot("coordinator settled") { !$0.running && !$0.messages.isEmpty }
        for request in [NativeThreadRequest.retry(expectedSessionID: snapshot.piSessionID, generation: snapshot.generation, operationID: UUID(), entryID: "irrelevant"),
                        .compact(expectedSessionID: snapshot.piSessionID, generation: snapshot.generation, operationID: UUID()),
                        .send(expectedSessionID: snapshot.piSessionID, generation: snapshot.generation, operationID: UUID(), text: "bypass", delivery: .steer),
                        .subagentCommand(expectedSessionID: snapshot.piSessionID, generation: snapshot.generation, operationID: UUID(), runID: "any", action: .resume)] {
            await #expect(throws: RemoteHostClientError.self) { try await coordinator.request(request) }
        }
        _ = try await rig.perform(p.id, .assign(operationID: UUID(), spaceID: space, title: "Worker", prompt: "slow"))
        try await eventually("worker launched") { rig.agents.current.count == 2 }
        let worker = try #require(rig.agents.current.values.first { $0.agent.id != id })
        let working = try await worker.snapshot("worker active") { $0.running }
        #expect(try await worker.send("manual steer", delivery: .steer, from: working).failureCode == nil)
        let steer = try await worker.waitForStdin("prompt", count: 2)
        #expect(steer["streamingBehavior"] as? String == "steer")
        // A worker's subagent rows work as in any thread: an unlisted run is the only refusal here.
        let unlisted = try await worker.request(.subagentCommand(expectedSessionID: working.piSessionID, generation: working.generation, operationID: UUID(), runID: "unlisted", action: .resume))
        #expect(unlisted.failureCode == "unknown_run")
        _ = try await rig.perform(p.id, .pause)
    }

    @Test func missingOwnerRuntimeCapabilityRefusesBeforeAnyExecution() async throws {
        let host = try RemoteHost(); defer { host.stop() }
        let client = try await host.typed(); defer { client.disconnect() }
        #expect(!client.capabilities.contains(RemoteProtocol.logicalProjectRuntimeCapability))
        await #expect(throws: RemoteHostClientError.self) { try await client.projectRuntime(.action(projectID: ProjectID(), expectedRevision: 1, request: .resume)) }
        let raw = try await host.raw(); defer { raw.closeConnection() }
        try raw.send(.logicalProjectRuntime(id: 80, request: .hosts))
        guard case .error(80, "unsupported", _) = try await raw.next() else { Issue.record("Expected capability refusal"); return }
        #expect(await host.server.listSessions().isEmpty)
    }

    /// "Any connected host": the coordinator's read lists each Mac the owner's app reaches, by the exact reference placement admits,
    /// and an assignment to one of its Spaces is admitted and placed on that host. Under "this Mac only" neither happens.
    @Test func anyConnectedHostIsListedForTheCoordinatorAndPlacesWorkThere() async throws {
        let rig = try Rig(); defer { rig.stop() }
        let server = rig.host.server
        let project = try await rig.create()
        let coordinator = try #require(try await rig.perform(project.id, .message(operationID: UUID(), text: "hello")).coordinatorAgentID)
        try await eventually("coordinator installed") { rig.agents.current[coordinator] != nil }
        let studio = ProjectHostReference.remote(hostID: UUID(), bindingID: UUID())
        let remoteSpace = Space(name: "acme-web", path: "/Users/dev/acme-web", repoKey: "github.com/acme/web")
        let placed = Locked<[ProjectHostReference]>([])
        server.onProjectDefaultModel = { "provider/model" }
        server.onProjectPlacement = { host, request, done in
            if case .execute = request { placed.withValue { $0.append(host) } }
            done(.failure(WireError("No executor in this test")))
        }
        // What this Mac's app reports it reaches (`projectExecutors`).
        try await server.enqueue { server.applyProjectExecutors(.hosts([.init(reference: studio, name: "studio", spaces: [remoteSpace])])) }
        let client = try ExtensionClient(path: rig.host.socketPath)
        func listed(_ id: Int) throws -> [ProjectHostOption] {
            try client.send(.projectRuntime(id: id, agentID: coordinator, projectID: project.id, expectedRevision: 0, request: .read))
            guard case .projectRuntime(id, _, _, _, let hosts) = try client.readReply() else { throw WireError("Project read missing") }
            return hosts
        }
        let assign = ProjectRuntimeRequest.assign(operationID: UUID(), spaceID: remoteSpace.id, title: "Remote", prompt: "work", host: studio)

        #expect(try listed(91).isEmpty, "this Mac only lists no other host")
        await #expect(throws: LogicalProjectsError.self) {
            try await server.projectTool(agentID: coordinator, projectID: project.id, expectedRevision: 0, request: assign)
        }
        #expect(server.state.projects.first?.linkedSpaces.contains { $0.destination == studio } == false, "a refused assignment links nothing")

        _ = try await server.updateRuntimeProject(project.id) { $0.settings.hostPolicy = .anyConnected }
        #expect(try listed(92) == [.init(reference: studio, name: "studio", spaces: [remoteSpace])])
        let assigned = try await server.projectTool(agentID: coordinator, projectID: project.id, expectedRevision: 0, request: assign)
        #expect(assigned.tasks.contains { $0.destination == studio && $0.spaceID == remoteSpace.id })
        #expect(assigned.linkedSpaces.contains { $0.destination == studio && $0.spaceID == remoteSpace.id && $0.provenance == .project })
        try await eventually("placed on the exact host") { placed.current == [studio] }
    }

    /// Fleet is seamless: another Mac with a checkout of a linked Space's repository runs the Project's work without anyone linking it,
    /// even when the Project may not add spaces. A Space of another repository there still needs a link.
    @Test func anotherMacWithTheSameRepositoryRunsALinkedSpaceWithoutAManualLink() async throws {
        let rig = try Rig(); defer { rig.stop() }
        let server = rig.host.server
        let local = Space(name: "acme-web", path: rig.host.dir.path, repoKey: "github.com/acme/web")
        try await server.addSpace(local)
        guard case .project(let project) = try await server.logicalProjects(.create(projectID: .init(), name: "Project", goal: "", linkedSpaceIDs: [local.id])) else { throw WireError("Project missing") }
        _ = try await server.updateRuntimeProject(project.id) { $0.settings.hostPolicy = .anyConnected; $0.settings.canRequestSpaceLinks = false }
        let coordinator = try #require(try await rig.perform(project.id, .message(operationID: UUID(), text: "hello")).coordinatorAgentID)
        try await eventually("coordinator installed") { rig.agents.current[coordinator] != nil }
        let studio = ProjectHostReference.remote(hostID: UUID(), bindingID: UUID())
        let checkout = Space(name: "web", path: "/Users/dev/web", repoKey: "github.com/acme/web"), other = Space(name: "docs", path: "/Users/dev/docs", repoKey: "github.com/acme/docs")
        server.onProjectDefaultModel = { "provider/model" }
        server.onProjectPlacement = { _, _, done in done(.failure(WireError("No executor in this test"))) }
        try await server.enqueue { server.applyProjectExecutors(.hosts([.init(reference: studio, name: "studio", spaces: [checkout, other])])) }
        func assign(_ space: Space) async throws -> Project {
            try await server.projectTool(agentID: coordinator, projectID: project.id, expectedRevision: 0,
                                         request: .assign(operationID: UUID(), spaceID: space.id, title: "Remote", prompt: "work", host: studio))
        }
        await #expect(throws: LogicalProjectsError.self) { try await assign(other) }
        let assigned = try await assign(checkout)
        #expect(assigned.tasks.contains { $0.destination == studio && $0.spaceID == checkout.id })
        #expect(assigned.linkedSpaces.filter { $0.destination == studio }.map(\.spaceID) == [checkout.id])
    }

    @Test func coordinatorDiscoversAndLinksSpacesWithoutApprovalOrQueuedMessages() async throws {
        let rig = try Rig(); defer { rig.stop() }
        let project = try await rig.create()
        let sent = try await rig.perform(project.id, .message(operationID: UUID(), text: "hello"))
        let coordinator = try #require(sent.coordinatorAgentID)
        try await eventually("coordinator installed") { rig.agents.current[coordinator] != nil }
        let directory = rig.host.dir.appendingPathComponent("linked-space")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let existing = Space(name: "Existing", path: directory.path)
        try await rig.host.server.addSpace(existing)
        let client = try ExtensionClient(path: rig.host.socketPath)
        try client.send(.projectRuntime(id: 90, agentID: coordinator, projectID: project.id, expectedRevision: 0, request: .read))
        guard case .projectRuntime(90, _, let spaces, _, _) = try client.readReply() else { throw WireError("Space listing missing") }
        #expect(spaces.contains { $0.id == existing.id })
        #expect(!spaces.contains { $0.hidden })
        let before = try #require(rig.host.server.state.projects.first)
        let operation = UUID()
        let request = ProjectRuntimeRequest.proposeSpace(operationID: operation, path: nil, spaceID: existing.id, originTaskID: nil)
        let linked = try await rig.host.server.projectTool(agentID: coordinator, projectID: project.id, expectedRevision: 0, request: request)
        #expect(linked.linkedSpaces.contains { $0.spaceID == existing.id && $0.provenance == .project })
        #expect(linked.spaceProposals.first { $0.operationID == operation }?.phase == .accepted)
        let replay = try await rig.host.server.projectTool(agentID: coordinator, projectID: project.id, expectedRevision: 0, request: request)
        #expect(replay.linkedSpaces.filter { $0.spaceID == existing.id }.count == 1)
        #expect(rig.host.server.state.projects.first?.messages.map(\.id) == before.messages.map(\.id))
        let fresh = rig.host.dir.appendingPathComponent("new-registration")
        try FileManager.default.createDirectory(at: fresh, withIntermediateDirectories: false)
        let registered = try await rig.host.server.projectTool(agentID: coordinator, projectID: project.id, expectedRevision: 0,
            request: .proposeSpace(operationID: UUID(), path: fresh.path, spaceID: nil, originTaskID: nil))
        let space = try #require(rig.host.server.state.spaces.first { $0.path == fresh.path })
        #expect(registered.linkedSpaces.contains { $0.spaceID == space.id })
        #expect(space.name == "new-registration", "a folder is named by its own name")
        // The Project's own folder is named by its id on disk; linked as a space it reads as the Project, not a UUID.
        let own = try LogicalProjectDirectory.directory(id: project.id, beside: rig.host.server.store.url)
        _ = try await rig.host.server.projectTool(agentID: coordinator, projectID: project.id, expectedRevision: 0,
            request: .proposeSpace(operationID: UUID(), path: own.path, spaceID: nil, originTaskID: nil))
        let ownSpace = try #require(rig.host.server.state.spaces.first { URL(fileURLWithPath: $0.path).lastPathComponent == project.id.rawValue })
        #expect(ownSpace.name == project.name)
        // Accepted links must not exhaust the old 32-proposal ceiling or duplicate links.
        for _ in 0..<33 {
            _ = try await rig.host.server.projectTool(agentID: coordinator, projectID: project.id, expectedRevision: 0,
                request: .proposeSpace(operationID: UUID(), path: nil, spaceID: existing.id, originTaskID: nil))
        }
        #expect(rig.host.server.state.projects.first?.linkedSpaces.filter { $0.spaceID == existing.id }.count == 1)
        #expect(rig.host.server.state.projects.first?.spaceProposals.contains { $0.phase == .pending } == false)
        _ = try await rig.host.server.updateRuntimeProject(project.id) { project in
            for _ in 0..<32 {
                let operation = UUID()
                project.spaceProposals.append(.init(id: operation, operationID: operation, path: directory.path, displayPath: directory.path))
            }
        }
        _ = try await rig.host.server.projectTool(agentID: coordinator, projectID: project.id, expectedRevision: 0,
            request: .proposeSpace(operationID: UUID(), path: nil, spaceID: existing.id, originTaskID: nil))
        await #expect(throws: (any Error).self) {
            try await rig.host.server.projectTool(agentID: coordinator, projectID: project.id, expectedRevision: 0,
                request: .proposeSpace(operationID: UUID(), path: fresh.appendingPathComponent("missing").path, spaceID: nil, originTaskID: nil))
        }
        let current = try #require(rig.host.server.state.projects.first)
        var settings = current.settings; settings.canRequestSpaceLinks = false
        _ = try await rig.host.server.logicalProjects(.settings(projectID: project.id, expectedRevision: current.revision, settings: settings))
        await #expect(throws: LogicalProjectsError.self) {
            try await rig.host.server.projectTool(agentID: coordinator, projectID: project.id, expectedRevision: 0,
                request: .proposeSpace(operationID: UUID(), path: directory.path, spaceID: nil, originTaskID: nil))
        }
    }

    @Test func proposalsAreExplicitConsumedApprovalsWithProjectProvenanceAndOwnerHostValidation() async throws {
        let rig = try Rig(); defer { rig.stop() }
        let p = try await rig.create()
        let directory = rig.host.dir.appendingPathComponent("approved-space")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let proposal = UUID()
        _ = try await rig.perform(p.id, .proposeSpace(operationID: proposal, path: directory.path, spaceID: nil, originTaskID: nil))
        #expect(rig.host.server.state.spaces.count == 1)
        _ = try await rig.perform(p.id, .decideSpace(proposalID: proposal, expectedProposalRevision: 1, accept: true))
        let current = try #require(rig.host.server.state.projects.first)
        #expect(current.spaceProposals.first?.phase == .accepted)
        #expect(current.linkedSpaces.last?.provenance == .project)
        #expect(current.messages.isEmpty, "A Space decision must not enqueue a coordinator prompt")
        let denied = UUID()
        _ = try await rig.perform(p.id, .proposeSpace(operationID: denied, path: "/does/not/exist", spaceID: nil, originTaskID: nil))
        _ = try await rig.perform(p.id, .decideSpace(proposalID: denied, expectedProposalRevision: 1, accept: false))
        _ = try await rig.perform(p.id, .decideSpace(proposalID: denied, expectedProposalRevision: 1, accept: true))
        #expect(rig.host.server.state.projects.first?.spaceProposals.last?.phase == .denied)
        let latest = try #require(rig.host.server.state.projects.first)
        var settings = latest.settings
        settings.allowedHosts = [.remote(hostID: UUID(), bindingID: UUID())]
        await #expect(throws: LogicalProjectsError.self) { try await rig.host.server.logicalProjects(.settings(projectID: p.id, expectedRevision: latest.revision, settings: settings)) }
        settings = latest.settings; settings.canRequestSpaceLinks = false
        _ = try await rig.host.server.logicalProjects(.settings(projectID: p.id, expectedRevision: latest.revision, settings: settings))
        await #expect(throws: LogicalProjectsError.self) { try await rig.perform(p.id, .proposeSpace(operationID: UUID(), path: directory.path, spaceID: nil, originTaskID: nil)) }
        #expect(rig.host.server.state.projects.first?.spaceProposals.count == 2)
    }
}
