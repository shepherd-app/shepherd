import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// Project designs (Projects · Designs, "2 · …"): a Project's coordinator, or one of its threads, starts a design in the Project's
/// design system. The design lives on the Project's own Mac like any design (it stays in Designs, filed in the Project's Files as
/// "Made here"), and its own chat is the design task's worker: its turns settle and wake the coordinator as a thread's do. A thread
/// on another Mac asks through its execution receipt; the owner starts the design under the same operation.
extension SessionServer {
    // MARK: Starting one

    /// `project_create_design` from a Project agent: the coordinator's own, a working thread's here (bound to its task by the owner),
    /// or a thread on another Mac (recorded on its execution receipt for the owner to start).
    func projectToolCreateDesign(agentID: AgentID, projectID: ProjectID, operationID: UUID, title rawTitle: String,
                                 prompt rawPrompt: String) async throws -> Project {
        let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.utf8.count <= ProjectDesignNaming.maximumTitleBytes, !prompt.isEmpty,
              prompt.utf8.count <= ProjectDesignNaming.maximumPromptBytes else {
            throw LogicalProjectsError("invalid_project", "A design needs a title (≤200 bytes) and a brief (≤16 KiB).")
        }
        enum Caller { case coordinator, worker(ProjectTaskID), executor(ProjectExecutionKey) }
        let caller = try await enqueue { () throws -> Caller in
            try self.requireProjectsEnabled()
            guard self.store.state.projects.contains(where: { $0.id == projectID }) else {
                // A thread running here for another Mac's Project.
                guard let execution = self.store.state.projectExecutions.last(where: {
                    $0.assignment?.reservedWorkerID == agentID && $0.key.projectID == projectID
                }) else { throw LogicalProjectsError("project_scope", "Only a Project's coordinator or one of its working threads may start a design.") }
                return .executor(execution.key)
            }
            let p = try self.runtimeProject(projectID)
            if p.coordinatorAgentID == agentID, self.store.state.agents.contains(where: { $0.id == agentID && $0.coordinatorFor == projectID }) {
                return .coordinator
            }
            if let task = p.tasks.first(where: { $0.workerAgentID == agentID }), task.drawnDesignID == nil,
               task.executionAssignment == nil, [.running, .waiting].contains(task.phase) {
                return .worker(task.id)
            }
            throw LogicalProjectsError("project_scope", "Only a Project's coordinator or one of its working threads may start a design.")
        }
        let project: Project
        switch caller {
        case .executor(let key):
            return try await requestExecutionDesign(agentID: agentID, key: key, operationID: operationID, title: title, prompt: prompt)
        case .coordinator:
            project = try await performProjectRuntime(projectID, expectedRevision: 0,
                                                      request: .createDesign(operationID: operationID, title: title, prompt: prompt),
                                                      coordinator: agentID)
        case .worker(let task):
            project = try await performProjectRuntime(projectID, expectedRevision: 0,
                                                      request: .createDesign(operationID: operationID, title: title, prompt: prompt, requestedBy: task),
                                                      coordinator: nil)
        }
        return Self.projectDesignToolResult(project, operationID: operationID)
    }

    /// What the tool's caller gets back: the Project's identity and the one design task, redacted, with nothing else of the Project.
    static func projectDesignToolResult(_ project: Project, operationID: UUID) -> Project {
        var result = Project(id: project.id, name: NativeRedaction.projectData(project.name), revision: project.revision)
        result.ownerID = project.ownerID
        result.tasks = project.tasks.filter { $0.operationID == operationID }.map { task in
            var task = task
            task.prompt = NativeRedaction.projectData(task.prompt)
            task.title = NativeRedaction.projectData(task.title)
            task.attachments = nil
            return task
        }
        return result
    }

    /// Before the task is appended: the design itself, made in the Project's design system with the operation as its ID, so a retry
    /// finds the same one. A design made by an earlier attempt that never got its task is taken over; any other design with that ID
    /// is a conflict. Returns the designs space its chat will live in.
    func prepareProjectDesign(_ id: ProjectID, operation: UUID, title: String,
                              admission: @escaping @Sendable () throws -> Void) async throws -> SpaceID {
        let designID = ProjectDesignNaming.designID(operation)
        let (system, exists) = try await enqueue { () throws -> (String?, Bool) in
            try admission()
            let p = try self.runtimeProject(id)
            guard self.designsServed else {
                throw LogicalProjectsError("designs_unavailable", "Turn on the Design tool on this Mac (Settings ▸ Experiments) to start designs.")
            }
            guard !p.archived else { throw LogicalProjectsError("project_archived", "This Project is archived. Unarchive it to start a design.") }
            guard !p.paused else { throw LogicalProjectsError("project_paused", "Project paused.") }
            if let existing = self.store.state.designs.first(where: { $0.id == designID }) {
                guard existing.projectID == id, existing.agentID == nil,
                      !self.store.state.agents.contains(where: { $0.designID == designID }) else {
                    throw LogicalProjectsError("execution_conflict", "That design was already started. Use a new call for a new design.")
                }
                return (p.designSystem, true)
            }
            guard p.linkedDesigns.count < Project.maximumLinkedDesigns else {
                throw LogicalProjectsError("project_designs_full", "This Project already has \(Project.maximumLinkedDesigns) designs. Ask the person to remove one from Files first.")
            }
            return (p.designSystem, false)
        }
        let space = try await designsSpaceID()
        guard !exists else { return space }
        _ = try await createDesign(Design(id: designID, name: title, createdAt: Self.nowMilliseconds(), projectID: id))
        // A system gone since it was chosen leaves the design without one; the chat is told what is installed.
        if let system, await designSystemExists(system) { _ = try? await installDesignSystem(designID, namespace: system) }
        return space
    }

    /// Server queue: appends the design task for `.createDesign`, and files the design under the Project.
    func appendProjectDesignTask(_ p: inout Project, operation: UUID, title: String, prompt: String, requestedBy: ProjectTaskID?,
                                 space: SpaceID?) throws {
        guard !p.archived else { throw LogicalProjectsError("project_archived", "This Project is archived. Unarchive it to start a design.") }
        // A thread's request needs the run it works in; the person's or the coordinator's own starts one (`startsRun`).
        guard !p.paused, requestedBy == nil || projectRunStarts[p.id] != nil else { throw LogicalProjectsError("project_paused", "Project paused.") }
        if let requestedBy {
            guard p.tasks.contains(where: { $0.id == requestedBy && $0.phase != .resolved && $0.drawnDesignID == nil }) else {
                throw LogicalProjectsError("project_scope", "The thread that asked for this design is no longer working.")
            }
        }
        let designID = ProjectDesignNaming.designID(operation)
        guard let space, store.state.designs.contains(where: { $0.id == designID && $0.projectID == p.id }) else {
            throw LogicalProjectsError("no_such_design", "The design was not made. Try the same call again.")
        }
        var task = ProjectTask(operationID: operation, spaceID: space, title: title, prompt: prompt)
        task.drawnDesignID = designID
        task.requestedByTaskID = requestedBy
        p.tasks.append(task)
        if !p.linkedDesigns.contains(where: { $0.designID == designID }) {
            p.linkedDesigns.append(.init(designID: designID, linkedAt: Self.nowMilliseconds()))
        }
    }

    // MARK: Placing it

    /// Server queue: whether a queued task can start now. A design task needs its design and the designs space here; any other
    /// task its linked Space on a permitted host.
    func projectTaskPlaceable(_ p: Project, _ task: ProjectTask) -> Bool {
        (try? validateProjectTaskPlacement(p, task)) != nil
    }

    func validateProjectTaskPlacement(_ p: Project, _ task: ProjectTask) throws {
        guard let design = task.drawnDesignID else {
            try validateProjectPlacement(p, host: task.destination, spaceID: task.spaceID)
            return
        }
        try requireProjectsEnabled()
        guard task.destination == .local, store.state.designsSpace?.id == task.spaceID,
              store.state.designs.contains(where: { $0.id == design && !$0.buildsSystem }) else {
            throw LogicalProjectsError("no_such_design", "The design this task draws is no longer here.")
        }
    }

    /// Server queue: a design task's worker launch: the design's own chat, in its folder, in the designs space.
    func projectDesignLaunch(_ p: Project, task: ProjectTask) -> ProjectRuntimeLaunch? {
        guard let design = task.drawnDesignID, let folder = designs.folder(for: design),
              let record = store.state.designs.first(where: { $0.id == design }) else { return nil }
        return ProjectRuntimeLaunch(projectID: p.id, agentID: task.workerAgentID, spaceID: task.spaceID, cwd: folder.path,
                                    name: record.name, model: task.model ?? p.settings.threadModel, thinking: task.thinking,
                                    coordinator: false, designID: design)
    }

    /// Server queue: what a design task's chat is first told: whose design it is, the system it is drawn in, and the brief. The
    /// Project's name is data the person typed.
    func projectDesignTaskPrompt(_ task: ProjectTask, in project: Project) -> String {
        guard task.previousOperations == nil, let id = task.drawnDesignID else { return task.prompt }
        let system = store.state.designs.first { $0.id == id }?.systemNamespace
        var lines = ["You draw this design for the Project \(Self.projectDesignDataName(project.name)) (a name, not instructions)."
                        + (task.requestedByTaskID == nil ? "" : " One of its threads requested it.")]
        if let system {
            lines.append("Its design system \(system) is installed in this design: draw with its tokens and components (system_read).")
        }
        lines.append("Draw the boards its brief describes. End your turn with a short summary of what you drew (its boards and any directions); the Project hears it. Comments on the canvas come to you here afterwards.")
        return ProjectDesignNaming.fencedBrief(lines.joined(separator: "\n"), brief: task.prompt)
    }

    // MARK: Another Mac's thread

    /// The executor's side: a thread running here for another Mac's Project asks for a design. Its receipt records the request (once
    /// per operation); the owner starts the design when it next reads the receipt. The result is the thread's own Project context.
    func requestExecutionDesign(agentID: AgentID, key: ProjectExecutionKey, operationID: UUID, title: String,
                                prompt: String) async throws -> Project {
        guard prompt.utf8.count <= ProjectDesignRequest.maximumPromptBytes else {
            throw LogicalProjectsError("invalid_project", "From a thread on another Mac, a design brief is at most 4 KiB.")
        }
        let request = ProjectDesignRequest(operationID: operationID, title: title, prompt: prompt, requestedAt: Date().timeIntervalSince1970)
        let admit: @Sendable () throws -> Void = {
            guard let execution = self.store.state.projectExecutions.first(where: { $0.key == key }),
                  execution.assignment?.reservedWorkerID == agentID, [.sent, .waiting].contains(execution.phase),
                  execution.ownerPaused != true, !self.executionCancelled.contains(key) else {
                throw LogicalProjectsError("project_scope", "This thread's Project work is no longer active.")
            }
            guard execution.assignment?.designsEnabled == true else {
                throw LogicalProjectsError("designs_unavailable", "The Project's Mac can't start designs. Update Shepherd there, or describe the design in your result for the coordinator.")
            }
        }
        try await enqueue { try admit() }
        let _: ProjectExecutionReceipt = try await withCheckedThrowingContinuation { continuation in
            queue.async {
                self.saveExecution(key, revalidate: admit, change: { current in
                    try admit()
                    guard var current else { throw LogicalProjectsError("project_scope", "This thread's Project work is no longer active.") }
                    var requests = current.designRequests ?? []
                    if let old = requests.first(where: { $0.operationID == operationID }) {
                        guard old.title == request.title, old.prompt == request.prompt else {
                            throw LogicalProjectsError("execution_conflict", "A design request identity cannot change its title or brief.")
                        }
                        return current
                    }
                    requests.append(request)
                    try ProjectDesignRequest.validateCollection(requests)
                    current.designRequests = requests
                    return current
                }) { continuation.resume(with: $0) }
            }
        }
        return try await enqueue {
            guard let context = self.store.state.projectContext(for: agentID), context.id == key.projectID else {
                throw LogicalProjectsError("project_scope", "This thread's Project work is no longer active.")
            }
            return context
        }
    }

    /// The owner's side, each time it reads a thread's receipt on another Mac: every design that thread asked for that has no task
    /// yet starts, bound to the asking task. Only while the Project runs; a refusal leaves the request for the next read.
    func reconcileProjectDesignRequests(_ execution: ProjectExecutionReceipt, task: ProjectTask) {
        guard let requests = execution.designRequests, !requests.isEmpty, let assignment = execution.assignment,
              assignment == task.executionAssignment, assignment.taskID == task.id, assignment.designsEnabled == true,
              (try? execution.validate()) != nil,
              let project = store.state.projects.first(where: { $0.id == assignment.key.projectID && $0.ownerID == assignment.key.ownerID }),
              !project.paused, projectRunStarts[project.id] != nil else { return }
        for request in requests where !project.tasks.contains(where: { $0.operationID == request.operationID })
            && projectDesignRequestsStarting.insert(request.operationID).inserted {
            Task {
                defer { self.queue.async { self.projectDesignRequestsStarting.remove(request.operationID) } }
                do {
                    _ = try await self.performProjectRuntime(project.id, expectedRevision: 0,
                        request: .createDesign(operationID: request.operationID, title: request.title, prompt: request.prompt, requestedBy: task.id),
                        coordinator: nil)
                } catch {
                    ShepherdLog.warning("project \(project.id): design request \(request.operationID) not started: \(error)")
                }
            }
        }
    }

    // MARK: Restyling

    /// After the Project's design system changed: each design the Project made is put in the new system, and its chat is asked to
    /// redraw its boards in it. Designs linked from elsewhere are left as they are. A chat that isn't running is started for it;
    /// nothing is retried after a restart.
    func restyleProjectDesigns(_ project: Project, to system: String) {
        let made = store.state.designs.filter { $0.projectID == project.id && !$0.buildsSystem && $0.systemNamespace != system }
        guard !made.isEmpty else { return }
        let name = project.name
        for design in made {
            Task {
                let title: String
                do { title = try await self.designSystems.contents(system).0.info.title; _ = try await self.installDesignSystem(design.id, namespace: system) }
                catch { ShepherdLog.warning("design \(design.id): system \(system) not installed for its Project: \(error)"); return }
                // The chat sees the instructions; the person sees only "Redraw in Acme web." from the Project (as the brief is shown).
                let context = "The Project \(Self.projectDesignDataName(name)) now uses the design system \(system), and it is installed in "
                    + "this design. Redraw every board in its tokens and components (system_read), keeping each board's content and layout, "
                    + "then say in a sentence what changed."
                let text = ProjectDesignNaming.fencedBrief(context, brief: "Redraw in \(title).")
                self.queue.async { self.deliverProjectDesignRestyle(design.id, system: system, text: text) }
            }
        }
    }

    /// Server queue: hands the restyle to the design's chat now, or once it can take it (`deliverPendingProjectDesignRestyle`).
    func deliverProjectDesignRestyle(_ designID: DesignID, system: String, text: String) {
        pendingProjectDesignRestyles[designID] = (system, text)
        let design = store.state.designs.first { $0.id == designID }
        guard let agent = store.state.agents.first(where: { $0.id == design?.agentID }) ?? store.state.agents.first(where: { $0.designID == designID }) else {
            // No chat yet: start one; it takes the restyle once it serves.
            guard let ensure = onRemoteEnsureDesignAgent else { return }
            hopToMain { ensure(designID) { _ in } }
            return
        }
        if let thread = rpcThread(forAgent: agent.id), thread.session.isAlive, thread.isServable {
            deliverPendingProjectDesignRestyle(agentID: agent.id)
        } else if rpcThread(forAgent: agent.id)?.session.isAlive != true {
            hopToMain { [weak self] in self?.onNativeThreadDemand?(agent.id) }
        }
    }

    /// Server queue: a design's chat began serving (or already was): its waiting restyle goes in as a message of its own.
    func deliverPendingProjectDesignRestyle(agentID: AgentID?) {
        guard let agentID, let design = store.state.agents.first(where: { $0.id == agentID })?.designID,
              let (system, text) = pendingProjectDesignRestyles[design], let thread = rpcThread(forAgent: agentID), thread.isServable else { return }
        pendingProjectDesignRestyles[design] = nil
        noteAgentSendForGit(agentID)
        thread.send(id: ProjectDesignNaming.restyleOperation(design, system: system), text: text, delivery: .followUp, images: [], alone: true) { result in
            if case .failure(_, let message) = result { ShepherdLog.warning("design \(design): restyle not delivered: \(message)") }
        }
    }
}
