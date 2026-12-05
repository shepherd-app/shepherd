import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

/// Project designs (Projects · Designs, step 2): the Project starts a design in its design system, the design's own chat is the
/// task's worker, its finished turn wakes the coordinator, and the design outlives the Project.
@Suite("Project design tasks", .integrationTimeLimit)
struct ProjectDesignTasksTests {
    private func refusal(_ code: String, or other: String? = nil, _ action: () async throws -> Any) async {
        do { _ = try await action(); Issue.record("Expected \(code)") }
        catch let error as LogicalProjectsError { #expect(error.code == code || error.code == other) }
        catch { Issue.record("Unexpected \(error)") }
    }

    private func rig(system: String? = "acme-web") async throws -> (ProjectRuntimeTests.Rig, Project) {
        let rig = try ProjectRuntimeTests.Rig()
        rig.host.server.setDesignsServed(true)
        for namespace in ["acme-web", "acme-mobile"] {
            rig.host.server.designSystems.register(.init(info: DesignSystemInfo(namespace: namespace, title: namespace, createdAt: 0),
                                                         files: ["tokens.css": Data(":root{--accent:#000}".utf8),
                                                                 "tokens.json": try JSONEncoder().encode(JSONValue.object([
                                                                     "format": .string(DesignSystemTokens.format), "name": .string(namespace),
                                                                     "colors": .array([]), "type": .array([]), "spacing": .array([]),
                                                                     "radii": .array([]), "components": .array([])]))]))
        }
        var project = try await rig.create()
        if let system {
            guard case .project(let chosen) = try await rig.host.server.logicalProjects(.setDesigns(projectID: project.id, expectedRevision: project.revision,
                                                                                                    designIDs: [], designSystem: system)) else { throw WireError("no project") }
            project = chosen
        }
        return (rig, project)
    }

    @Test func aProjectDesignIsDrawnInItsSystemByItsOwnChatAndItsFinishedTurnWakesTheCoordinator() async throws {
        let (rig, project) = try await rig(); defer { rig.stop() }
        // The person asks; the coordinator starts the design with its tool.
        let asked = try await rig.perform(project.id, .message(operationID: UUID(), text: "hello"))
        let coordinator = try #require(asked.coordinatorAgentID)
        try await eventually("the coordinator's turn ran") {
            rig.agents.current[coordinator]?.stdin("prompt").count == 1 && rig.host.server.rpcThread(forAgent: coordinator)?.running == false
        }
        let operation = UUID(), designID = ProjectDesignNaming.designID(operation)
        let started = try await rig.host.server.projectTool(agentID: coordinator, projectID: project.id, expectedRevision: 0,
            request: .createDesign(operationID: operation, title: "Pricing page", prompt: "Draw a pricing page for partners: three plans, Growth highlighted"))
        let task = try #require(started.tasks.first { $0.operationID == operation })
        #expect(started.tasks.count == 1 && started.messages.isEmpty)
        #expect(task.drawnDesignID == designID && task.requestedByTaskID == nil)
        #expect(rig.host.server.state.projects.first?.linkedDesigns.map(\.designID).contains(designID) == true)
        // The design is an ordinary design here: in Designs, made by this Project, in its design system.
        let design = try #require(rig.host.server.state.designs.first { $0.id == designID })
        #expect(design.projectID == project.id && design.name == "Pricing page")
        try await eventually("the design is in the Project's system") {
            rig.host.server.state.designs.first { $0.id == designID }?.systemNamespace == "acme-web"
        }

        // Its worker is the design's own chat, told the brief once, behind a lead the chat doesn't show.
        try await eventually("the design's chat takes the brief") {
            rig.agents.current[task.workerAgentID]?.stdin("prompt").count == 1
        }
        let chat = try #require(rig.host.server.state.agents.first { $0.id == task.workerAgentID })
        #expect(chat.designID == designID && rig.host.server.state.isDesignAgent(chat))
        #expect(chat.spaceID == rig.host.server.state.designsSpace?.id)
        #expect(rig.host.server.state.designs.first { $0.id == designID }?.agentID == chat.id)
        let sent = try #require(rig.agents.current[task.workerAgentID]?.stdin("prompt").first?["message"] as? String)
        #expect(sent.hasPrefix(ProjectDesignNaming.briefOpen) && sent.contains("acme-web"))
        #expect(DesignViewRecord.strippingFence(from: sent) == "Draw a pricing page for partners: three plans, Growth highlighted")

        // Its finished turn settles the task and queues the coordinator's worker event, as any thread's does.
        try await eventually("settled design task with its event") {
            guard let p = rig.host.server.state.projects.first(where: { $0.id == project.id }),
                  p.tasks.first(where: { $0.id == task.id })?.phase == .settled else { return false }
            return p.messages.contains { $0.source?.taskID == task.id && $0.source?.kind == .settled }
        }
        try await eventually("the coordinator hears it") {
            rig.agents.current[coordinator]?.stdin("prompt").contains { ($0["message"] as? String)?.contains("Worker event") == true } == true
        }

        // The same call again is the same design; the same identity with other words is refused.
        let again = try await rig.perform(project.id, .createDesign(operationID: operation, title: "Pricing page",
                                                                    prompt: "Draw a pricing page for partners: three plans, Growth highlighted"))
        #expect(again.tasks.filter { $0.drawnDesignID == designID }.count == 1)
        #expect(rig.host.server.state.designs.filter { $0.projectID == project.id }.count == 1)
        // (the latest command's receipt answers first when it is this one)
        await refusal("execution_conflict", or: "operation_conflict") {
            try await rig.perform(project.id, .createDesign(operationID: operation, title: "Another page", prompt: "Draw a different page"))
        }

        // Files lists it as made here.
        guard case .designs(let files) = try await rig.host.server.logicalProjects(.designs(projectID: project.id)) else { throw WireError("no designs") }
        #expect(files.linked.first { $0.id == designID }?.madeHere == true)
    }

    @Test func aWorkingThreadMayStartADesignBoundToItsOwnTaskAndNoOtherAgentMay() async throws {
        let (rig, project) = try await rig(system: nil); defer { rig.stop() }
        let space = try #require(project.linkedSpaces.first?.spaceID)
        let assigned = try await rig.perform(project.id, .assign(operationID: UUID(), spaceID: space, title: "Build the checkout widget", prompt: "slow"))
        let worker = try #require(assigned.tasks.first)
        try await eventually("the worker is working") {
            rig.host.server.state.projects.first?.tasks.first { $0.id == worker.id }?.phase == .running
        }
        let operation = UUID()
        let result = try await rig.host.server.projectTool(agentID: worker.workerAgentID, projectID: project.id, expectedRevision: 0,
                                                           request: .createDesign(operationID: operation, title: "Plan card", prompt: "Draw the plan card"))
        // The caller sees only its new design task, never the rest of the Project.
        #expect(result.tasks.map(\.operationID) == [operation] && result.messages.isEmpty && result.memory.isEmpty)
        let task = try #require(rig.host.server.state.projects.first?.tasks.first { $0.operationID == operation })
        #expect(task.requestedByTaskID == worker.id && task.drawnDesignID == ProjectDesignNaming.designID(operation))

        // An agent that isn't the Project's (a stranger, or the new design's own chat) can't start one.
        await refusal("project_scope") {
            try await rig.host.server.projectTool(agentID: AgentID(), projectID: project.id, expectedRevision: 0,
                                                  request: .createDesign(operationID: UUID(), title: "X", prompt: "Draw X"))
        }
        await refusal("project_scope") {
            try await rig.host.server.projectTool(agentID: task.workerAgentID, projectID: project.id, expectedRevision: 0,
                                                  request: .createDesign(operationID: UUID(), title: "X", prompt: "Draw X"))
        }
        for pi in rig.agents.current.values { pi.release(1); pi.release(2) }
    }

    @Test func withTheDesignToolOffOrTheProjectArchivedNothingIsMade() async throws {
        let (rig, project) = try await rig(system: nil); defer { rig.stop() }
        rig.host.server.setDesignsServed(false)
        await refusal("designs_unavailable") {
            try await rig.perform(project.id, .createDesign(operationID: UUID(), title: "Pricing page", prompt: "Draw it"))
        }
        #expect(rig.host.server.state.designs.isEmpty)
        #expect(rig.host.server.state.projects.first?.tasks.isEmpty == true)
    }

    @Test func changingTheSystemRestylesOnlyTheDesignsTheProjectMadeAndDeletingTheProjectKeepsThem() async throws {
        let (rig, project) = try await rig(); defer { rig.stop() }
        let linked = Design(name: "Checkout widget", createdAt: 1_000)
        _ = try await rig.host.server.createDesign(linked)
        _ = try await rig.host.server.installDesignSystem(linked.id, namespace: "acme-web")
        let operation = UUID(), designID = ProjectDesignNaming.designID(operation)
        _ = try await rig.perform(project.id, .createDesign(operationID: operation, title: "Pricing page", prompt: "Draw a pricing page"))
        let task = try #require(rig.host.server.state.projects.first?.tasks.first { $0.operationID == operation })
        try await eventually("the design task settled") {
            rig.host.server.state.projects.first?.tasks.first { $0.id == task.id }?.phase == .settled
        }
        var current = try #require(rig.host.server.state.projects.first { $0.id == project.id })
        guard case .project(let withLink) = try await rig.host.server.logicalProjects(.setDesigns(projectID: project.id, expectedRevision: current.revision,
            designIDs: current.linkedDesigns.map(\.designID) + [linked.id], designSystem: "acme-web")) else { throw WireError("no project") }
        guard case .project = try await rig.host.server.logicalProjects(.setDesigns(projectID: project.id, expectedRevision: withLink.revision,
            designIDs: withLink.linkedDesigns.map(\.designID), designSystem: "acme-mobile")) else { throw WireError("no project") }

        // The design it made moves to the new system and its chat is asked to redraw; the linked one stays as it was.
        try await eventually("the made design restyled") {
            rig.host.server.state.designs.first { $0.id == designID }?.systemNamespace == "acme-mobile"
                && rig.agents.current[task.workerAgentID]?.stdin("prompt").count == 2
        }
        let restyle = try #require(rig.agents.current[task.workerAgentID]?.stdin("prompt").last?["message"] as? String)
        #expect(restyle.contains("acme-mobile"))
        // The person sees only the Project's short request in the design's chat, never the instructions.
        #expect(ProjectDesignNaming.strippingBrief(restyle) == "Redraw in acme-mobile.")
        #expect(rig.host.server.state.designs.first { $0.id == linked.id }?.systemNamespace == "acme-web")

        // Deleting the Project keeps its design in Designs, no longer anyone's.
        current = try #require(rig.host.server.state.projects.first { $0.id == project.id })
        _ = try await rig.host.server.projectRuntime(project.id, expectedRevision: current.revision, request: .pause, byPerson: true)
        try await eventually("paused") { rig.host.server.state.projects.first?.interruptPending == false }
        current = try #require(rig.host.server.state.projects.first { $0.id == project.id })
        _ = try await rig.host.server.logicalProjects(.delete(projectID: project.id, expectedRevision: current.revision))
        #expect(rig.host.server.state.projects.isEmpty)
        let kept = try #require(rig.host.server.state.designs.first { $0.id == designID })
        #expect(kept.projectID == nil)
        #expect(try rig.host.persisted().designs.first { $0.id == designID }?.projectID == nil)
    }
}

/// A Project thread running on another Mac asks for a design: its executor records the request on the thread's receipt (where the
/// Project's own Mac reads it), never starting a design there, and only for an owner that said it starts designs.
@Suite("Project design requests from another Mac", .integrationTimeLimit)
struct ProjectDesignRequestTests {
    private func ask(_ rig: ProjectExecutionTests.Rig, _ assignment: ProjectExecutionAssignment, _ operation: UUID, prompt: String = "Draw the plan card") throws -> ExtensionReply {
        let client = try ExtensionClient(path: rig.host.socketPath)
        defer { client.closeConnection() }
        try client.send(.projectRuntime(id: 81, agentID: assignment.reservedWorkerID, projectID: assignment.key.projectID, expectedRevision: 0,
                                        request: .createDesign(operationID: operation, title: "Plan card", prompt: prompt)))
        return try client.readReply()
    }

    @Test(arguments: [true, false])
    func theExecutorRecordsTheRequestOnlyForAnOwnerThatStartsDesigns(_ enabled: Bool) async throws {
        let rig = try ProjectExecutionTests.Rig(); defer { rig.stop() }
        var assignment = try await rig.assignment("ask")
        if enabled { assignment.designsEnabled = true }
        _ = try await rig.host.server.projectExecution(.execute(assignment))
        try await eventually("the executor's thread is working") { [.sent, .waiting].contains(rig.receipt(assignment)?.phase) }
        let operation = UUID()
        let reply = try ask(rig, assignment, operation)
        if enabled {
            guard case .projectRuntime(_, let context, _, _, _) = reply else { Issue.record("Expected the thread's context, got \(reply)"); return }
            #expect(context.id == assignment.key.projectID)
            let requests = try #require(rig.receipt(assignment)?.designRequests)
            #expect(requests.map(\.operationID) == [operation] && requests.first?.title == "Plan card")
            // Nothing is made on this Mac: the Project's own Mac starts it.
            #expect(rig.host.server.state.designs.isEmpty)
            // The same call again is the same request; the same identity with other words is refused.
            _ = try ask(rig, assignment, operation)
            #expect(rig.receipt(assignment)?.designRequests?.count == 1)
            guard case .error(_, let code, _) = try ask(rig, assignment, operation, prompt: "Something else") else { Issue.record("Expected a conflict"); return }
            #expect(code == "execution_conflict")
        } else {
            guard case .error(_, let code, _) = reply else { Issue.record("Expected a refusal, got \(reply)"); return }
            #expect(code == "designs_unavailable")
            #expect(rig.receipt(assignment)?.designRequests == nil)
        }
    }
}

extension ProjectDesignRequestTests {
    /// The owner's side: reading the thread's receipt starts the design it asked for on the Project's Mac, bound to the asking task.
    @Test func theProjectsMacStartsTheDesignAThreadOnAnotherMacAskedFor() async throws {
        let rig = try ProjectExecutionTests.Rig(); defer { rig.stop() }
        var assignment = try await rig.assignment("ask")
        assignment.designsEnabled = true
        guard case .project(let project) = try await rig.owner.server.logicalProjects(.create(projectID: assignment.key.projectID, name: "Acme Pay", goal: "")) else { throw WireError("owner") }
        assignment.key.ownerID = project.ownerID
        let space = try #require(rig.host.server.state.spaces.first { $0.id == assignment.executorSpaceID })
        let host = ProjectHostReference.remote(hostID: UUID(), bindingID: UUID())
        let assigned = assignment
        _ = try await rig.owner.server.updateRuntimeProject(project.id) { owner in
            owner.settings.allowedHosts = [.local, host]
            owner.linkedSpaces = [.init(spaceID: space.id, linkedAt: 0, host: host)]
            var task = ProjectTask(id: assigned.taskID, operationID: assigned.key.operationID, workerAgentID: assigned.reservedWorkerID,
                spaceID: space.id, title: assigned.title, prompt: assigned.prompt, phase: .running, host: host)
            task.executionAssignment = assigned
            owner.tasks = [task]
        }
        rig.owner.server.setDesignsServed(true)
        rig.owner.server.setProjectExecutionSpaces([host: [space]])
        // The design's chat launches on the owner; held, so the test reads the reservation alone.
        let launches = Locked<[ProjectRuntimeLaunch]>([])
        rig.owner.server.onProjectRuntimeLaunch = { launch, _ in launches.withValue { $0.append(launch) } }
        _ = try await rig.owner.server.projectRuntime(project.id, expectedRevision: rig.owner.server.state.projects[0].revision, request: .resume)
        _ = try await rig.host.server.projectExecution(.execute(assignment))
        try await eventually("the executor's thread is working") { [.sent, .waiting].contains(rig.receipt(assignment)?.phase) }

        let operation = UUID()
        let client = try ExtensionClient(path: rig.host.socketPath)
        try client.send(.projectRuntime(id: 82, agentID: assignment.reservedWorkerID, projectID: assignment.key.projectID, expectedRevision: 0,
                                        request: .createDesign(operationID: operation, title: "Plan card", prompt: "Draw the plan card")))
        _ = try client.readReply(); client.closeConnection()
        #expect(rig.receipt(assignment)?.designRequests?.count == 1)

        let typed = try await rig.remote.typed(); defer { typed.disconnect() }
        rig.owner.server.onProjectPlacement = { _, request, completion in
            Task {
                do { completion(.success(try await typed.projectExecution(request))) }
                catch { completion(.failure(error)) }
            }
        }
        rig.owner.server.reconcileProjectExecutions(host: host)
        let designID = ProjectDesignNaming.designID(operation)
        try await eventually("the owner started the design") {
            rig.owner.server.state.projects.first?.tasks.contains { $0.drawnDesignID == designID } == true
        }
        let task = try #require(rig.owner.server.state.projects.first?.tasks.first { $0.drawnDesignID == designID })
        #expect(task.requestedByTaskID == assignment.taskID && task.destination == .local)
        #expect(rig.owner.server.state.designs.first { $0.id == designID }?.projectID == project.id)
        try await eventually("its chat launched on the owner") { launches.current.contains { $0.designID == designID } }
        // Reading the receipt again starts nothing new.
        rig.owner.server.reconcileProjectExecutions(host: host)
        try await rig.owner.server.enqueue {}
        #expect(rig.owner.server.state.projects.first?.tasks.filter { $0.drawnDesignID != nil }.count == 1)
        #expect(rig.host.server.state.designs.isEmpty)
    }
}
