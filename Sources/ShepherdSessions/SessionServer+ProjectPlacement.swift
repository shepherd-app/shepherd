import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

extension SessionServer {
    /// Advertised by the owner's transport directory, not by a viewer or a model.
    public func setProjectExecutionSpaces(_ spaces: [ProjectHostReference: [Space]]) {
        queue.async {
            // Mirror only currently visible routes, not historical tombstones. Reappearing routes get new grants.
            // Display-only changes and refreshes of other Spaces must not revoke this exact path/binding.
            var authority: [ProjectHostReference: [SpaceID: UUID]] = [:]
            for (host, directory) in spaces {
                for space in directory where !space.hidden {
                    let unchanged = self.projectExecutionSpaces[host]?.contains { $0.id == space.id && $0.path == space.path && !$0.hidden } == true
                    authority[host, default: [:]][space.id] = unchanged ? (self.projectExecutionSpaceAuthority[host]?[space.id] ?? UUID()) : UUID()
                }
            }
            self.projectExecutionSpaceAuthority = authority
            self.projectExecutionSpaces = spaces
        }
    }

    /// A link's Space as its own host lists it now: the owner's for this Mac, the app's inventory for another; nil when not listed.
    func projectLinkedSpace(_ link: ProjectSpaceLink) -> Space? {
        (link.destination == .local ? store.state.spaces : projectExecutionSpaces[link.destination] ?? []).first { $0.id == link.spaceID && !$0.hidden }
    }

    func validateProjectDestination(_ host: ProjectHostReference, spaceID: SpaceID) throws {
        if host != .local, projectPlacementThroughApp, !appRelayConnected { throw LogicalProjectsError("app_closed", Self.appClosedForPlacement) }
        let spaces = host == .local ? store.state.spaces : projectExecutionSpaces[host] ?? []
        guard Project.validID(spaceID.rawValue), spaces.contains(where: { $0.id == spaceID && !$0.hidden }) else {
            throw LogicalProjectsError(host == .local ? "no_such_space" : "project_destination", "Space or exact host binding is unavailable, offline or does not support Project execution. No local fallback is allowed.")
        }
    }

    /// A coordinator's per-task model: one this owner lists, or nil for the Project's thread model.
    func projectTaskModel(_ model: String?) throws -> String? {
        guard let model = model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty else { return nil }
        guard model.utf8.count <= 512, modelListing().models.contains(model) else {
            throw LogicalProjectsError("project_model", "Model \(model) is not available on this owner. Omit it to use the Project's thread model.")
        }
        return model
    }

    /// The person's images a coordinator attaches to one task activation, resolved against this Project's own retained conversation:
    /// each id must name one of its human messages' stored images, within one native send's limits. Their bytes reach only a thread on
    /// this owner (a remote assignment carries text alone), and only a model the catalog does not list as text-only; either refuses
    /// here rather than send the turn without the images.
    func projectAttachments(_ p: Project, ids: [UUID]?, host: ProjectHostReference, model: String?) throws -> [ProjectAttachment]? {
        guard let ids, !ids.isEmpty else { return nil }
        guard ids.count <= NativeImage.maxPerSend, Set(ids).count == ids.count else {
            throw LogicalProjectsError("invalid_attachment", "Attach at most \(NativeImage.maxPerSend) distinct images.")
        }
        guard host == .local else {
            throw LogicalProjectsError("unsupported", "Image attachments reach only threads on the Project's own Mac. Describe the image in the prompt for another host.")
        }
        let available = p.conversationAttachments
        let found = try ids.map { id in
            guard let attachment = available.first(where: { $0.id == id }) else {
                throw LogicalProjectsError("no_such_attachment", "\(id.uuidString.lowercased()) is not one of the person's images in this Project's conversation. Use an id from project_read attachments.")
            }
            guard attachment.mimeType.hasPrefix("image/"), (0...NativeImage.maxBytes).contains(attachment.byteCount) else {
                throw LogicalProjectsError("invalid_attachment", "\(id.uuidString.lowercased()) is not an image of at most 2 MiB.")
            }
            return attachment
        }
        guard found.reduce(0, { $0 + $1.byteCount }) <= NativeImage.maxBytesPerSend else {
            throw LogicalProjectsError("invalid_attachment", "Attached images exceed 5 MiB together. Attach fewer.")
        }
        let listing = modelListing()
        if let model = model ?? p.settings.threadModel ?? listing.defaultModel, listing.withoutImages?.contains(model) == true {
            throw LogicalProjectsError("project_model_images", "Model \(model) takes no image input. Name an image-capable model, or describe the images in the prompt.")
        }
        return found
    }

    /// A coordinator's per-task thinking level, or nil for the owner's default.
    static func projectTaskThinking(_ level: String?) throws -> String? {
        guard let level = level?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !level.isEmpty else { return nil }
        guard ThinkingLevel(rawValue: level) != nil else {
            throw LogicalProjectsError("invalid_project", "Thinking must be one of " + ThinkingLevel.allCases.map(\.rawValue).joined(separator: ", ") + ".")
        }
        return level
    }

    func validateProjectPlacement(_ p: Project, host: ProjectHostReference, spaceID: SpaceID) throws {
        try requireProjectsEnabled()
        guard p.settings.hostPolicy == .anyConnected || p.settings.allowedHosts.contains(host),
              p.linkedSpaces.contains(where: { $0.destination == host && $0.spaceID == spaceID }) else {
            throw LogicalProjectsError("project_scope", "Choose an explicitly linked Space on a permitted owner-relative host.")
        }
        try validateProjectDestination(host, spaceID: spaceID)
        if host != .local, onProjectPlacement == nil { throw LogicalProjectsError("unsupported", "Owner placement is unavailable.") }
    }

    /// `brief` is the Project brief block this activation carries (`ProjectTask.carryBrief`), put ahead of the prompt so an executor
    /// of any version delivers it.
    func projectAssignment(_ project: Project, task: ProjectTask, brief: String = "", defaultModel: String?) throws -> ProjectExecutionAssignment {
        // A nil executor model would silently pick that host's provider. Pin the owner's model.
        guard let model = task.model ?? project.settings.threadModel ?? defaultModel else {
            throw LogicalProjectsError("project_model", "Choose an explicit worker model before remote placement; the owner default is unavailable.")
        }
        let memory = project.memory.map { var entry = $0; entry.text = NativeRedaction.projectData(entry.text)
            entry.source = NativeRedaction.projectData(entry.source); return entry }
        var assignment = ProjectExecutionAssignment(key: .init(ownerID: project.ownerID, projectID: project.id, operationID: task.operationID),
            taskID: task.id, reservedWorkerID: task.workerAgentID, executorSpaceID: task.spaceID,
            title: NativeRedaction.projectData(task.title), prompt: brief + NativeRedaction.projectData(task.prompt),
            goal: NativeRedaction.projectData(project.goal), instructions: NativeRedaction.projectData(project.settings.instructions),
            memory: Project.briefMemory(memory), model: model)
        assignment.memoryFacts = Project.briefMemoryFacts(memory)
        assignment.memoryOmittedCount = memory.count - (assignment.memoryFacts?.count ?? 0)
        assignment.thinking = task.thinking
        assignment.publicationsEnabled = true
        try assignment.validate()
        guard assignment.nativePrompt.utf8.count <= RPCThreadState.textLimit else {
            throw LogicalProjectsError("invalid_execution", "Assignment plus selected Project context exceeds 16 KiB. Shorten it before dispatch.")
        }
        return assignment
    }

    /// Change hints and reconnects only pull retained receipts; never mint an operation or launch.
    public func reconcileProjectExecutions(host: ProjectHostReference, key: ProjectExecutionKey? = nil) {
        queue.async {
            for project in self.store.state.projects {
                for artifact in project.artifacts where artifact.executor == host && artifact.state == .staged {
                    self.startPublicationTransfer(artifact)
                }
                for task in project.tasks where task.destination == host {
                    guard let assignment = task.executionAssignment, key == nil || key == assignment.key else { continue }
                    self.requestProjectPlacement(task, request: .snapshot(key: assignment.key, watch: true))
                }
            }
        }
    }

    public func validateProjectPlacementRequest(_ request: ProjectExecutionRequest) async throws {
        try await enqueue { try self.requireProjectPlacementAdmission(request) }
    }

    private func requireProjectPlacementAdmission(_ request: ProjectExecutionRequest) throws {
        switch request {
        case .execute, .resume, .answer:
            try requireProjectsEnabled()
            guard let project = store.state.projects.first(where: { $0.id == request.key.projectID && $0.ownerID == request.key.ownerID }),
                  !project.paused, projectRunStarts[project.id] != nil else {
                throw LogicalProjectsError("project_paused", "Project placement admission was revoked.")
            }
        case .pause, .cancel, .snapshot, .worker, .publicationRead, .result: break
        }
    }

    func requestProjectPlacement(_ task: ProjectTask, request: ProjectExecutionRequest) {
        guard (try? requireProjectPlacementAdmission(request)) != nil else { return }
        guard let assignment = task.executionAssignment, let transport = onProjectPlacement else { return }
        let key = assignment.key, epoch = logicalProjectEpoch
        // Coalesce hints, not mutations: Pause must overtake an in-flight execute immediately.
        if case .snapshot = request {
            guard projectPlacementReads.insert(key).inserted else { projectPlacementAgain.insert(key); return }
        }
        if case .execute = request {
            guard let project = store.state.projects.first(where: { $0.id == key.projectID }), !project.paused,
                  projectRunStarts[project.id] != nil,
                  (try? validateProjectPlacement(project, host: task.destination, spaceID: task.spaceID)) != nil else { return }
        }
        hopToMain { transport(task.destination, request) { result in
            self.queue.async {
                guard self.logicalProjectEpoch == epoch else { return }
                if case .snapshot = request { self.projectPlacementReads.remove(key) }
                let outdated: Bool
                if case .failure(let error as LogicalProjectsError) = result, error.code == Self.executorOutdatedCode { outdated = true } else { outdated = false }
                if case .answer = request {
                    self.changeRuntimeProject(key.projectID, { p in
                        guard let i = p.tasks.firstIndex(where: { $0.id == task.id && $0.operationID == key.operationID }) else { return }
                        switch result {
                        case .success: p.tasks[i].pendingAnswer?.phase = .delivered
                        case .failure(let error): p.tasks[i].pendingAnswer?.phase = (error as? LogicalProjectsError)?.code == "project_paused" ? .queued : .unknown
                        }
                    })
                }
                switch result {
                case .success(let value):
                    self.applyProjectExecution(value.receipt, task: task)
                    self.reconcileProjectPublications(value.receipt, task: task)
                case .failure(let refusal as LogicalProjectsError) where outdated:
                    // Refused before anything was sent, so the task can't be running there: it fails now and says why.
                    self.changeRuntimeProject(key.projectID, { p in
                        guard let i = p.tasks.firstIndex(where: { $0.id == task.id && $0.operationID == key.operationID }), p.tasks[i].phase.occupiesSlot else { return }
                        p.tasks[i].phase = .failed; p.tasks[i].error = Self.executionText(refusal.description); p.tasks[i].revision += 1
                    }) { p in if !p.paused { self.pumpProject(p.id) } }
                case .failure(let error):
                    let detail = Self.executionText(NativeRedaction.projectData(String(describing: error)))
                    // A timeout/disconnect is not a refusal or free capacity. Reconnect reads
                    // this exact key. Even a missing receipt after restart never authorizes replay.
                    self.changeRuntimeProject(key.projectID, { p in
                        guard let i = p.tasks.firstIndex(where: { $0.id == task.id && $0.operationID == key.operationID }), p.tasks[i].phase.occupiesSlot else { return }
                        if case .snapshot = request, p.tasks[i].error != nil { return }
                        p.tasks[i].error = "Executor outcome unavailable; original reservation retained. " + detail
                    })
                }
                // A refused execute left nothing there to read.
                if case .execute = request, !outdated { self.requestProjectPlacement(task, request: .snapshot(key: key, watch: true)) }
                if self.projectPlacementAgain.remove(key) != nil { self.requestProjectPlacement(task, request: .snapshot(key: key, watch: true)) }
            }
        } }
    }

    /// What an executor of an older build records on every normal settle.
    static let legacySettledOutcome = "Native turn settled; success was not inferred."
    /// The owner's app refused an execute because the executor's build would run it in the Space's own checkout
    /// (no `projectWorktreesCapability`).
    public static let executorOutdatedCode = "executor_outdated"

    private func applyProjectExecution(_ receipt: ProjectExecutionReceipt, task: ProjectTask) {
        guard let assignment = task.executionAssignment, receipt.key == assignment.key else { return }
        if let echoed = receipt.assignment, echoed != assignment {
            // The executor read the assignment differently (a field one build has and the other doesn't), so none of its
            // receipts can ever match: the task fails visibly instead of staying reserved.
            changeRuntimeProject(assignment.key.projectID, { p in
                guard let i = p.tasks.firstIndex(where: { $0.id == task.id && $0.operationID == assignment.key.operationID }),
                      p.tasks[i].phase.occupiesSlot else { return }
                p.tasks[i].phase = .failed; p.tasks[i].revision += 1
                p.tasks[i].error = "The other Mac read this assignment differently from what this Mac sent; one of them runs an older Shepherd. "
                    + "Update Shepherd on both Macs, then assign the task again."
            }) { p in if !p.paused { self.pumpProject(p.id) } }
            return
        }
        guard receipt.assignment != nil || receipt.phase == .cancelled, (try? receipt.validate()) != nil else { return }
        if receipt.assignment != nil, receipt.previousOperationID != task.previousOperations?.last { return }
        guard let current = store.state.projects.first(where: { $0.id == assignment.key.projectID })?.tasks.first(where: { $0.id == task.id }),
              current.operationID == assignment.key.operationID,
              current.executionReceipt.map({ $0.revision < receipt.revision || (current.phase == .unknown && $0.revision == receipt.revision) }) ?? true else { return }
        changeRuntimeProject(assignment.key.projectID, { p in
            guard let i = p.tasks.firstIndex(where: { $0.id == task.id && $0.operationID == assignment.key.operationID }),
                  p.tasks[i].executionReceipt.map({ $0.revision < receipt.revision || (p.tasks[i].phase == .unknown && $0.revision == receipt.revision) }) ?? true else { return }
            let wasResolved = p.tasks[i].phase == .resolved
            p.tasks[i].executionReceipt = receipt
            p.tasks[i].workerSessionID = receipt.sessionID
            p.tasks[i].question = receipt.phase == .waiting ? receipt.question : nil
            // A normal settle is no error, as a local task's isn't; an executor before this said so in words.
            p.tasks[i].error = receipt.phase == .settled && receipt.outcome == Self.legacySettledOutcome ? nil : receipt.outcome
            p.tasks[i].revision += 1
            switch receipt.phase {
            case .reserved, .sendReserved: p.tasks[i].phase = .reserved
            case .sent, .interruptPending: p.tasks[i].phase = .running
            case .waiting: p.tasks[i].phase = .waiting
            case .unknown: p.tasks[i].phase = .unknown
            case .failed: p.tasks[i].phase = .failed
            case .cancelled: p.tasks[i].phase = receipt.matchedUserEntryID == nil ? .failed : .settled
            case .settled: p.tasks[i].phase = .settled
            }
            if wasResolved { p.tasks[i].phase = .resolved; p.tasks[i].question = nil }
            if p.tasks[i].phase == .settled { p.tasks[i].settledAt = Date().timeIntervalSince1970 * 1000 }
            let kind: ProjectEventSource.Kind?
            switch receipt.phase { case .waiting: kind = .question; case .settled: kind = .settled; case .failed: kind = .failed; default: kind = nil }
            if let kind, !wasResolved {
                let source = ProjectEventSource(kind: kind, taskID: task.id, operationID: task.operationID,
                    workerAgentID: task.workerAgentID, sessionID: receipt.sessionID, dialogID: kind == .question ? receipt.questionID : nil,
                    generation: receipt.generation)
                let evidence = ["questionID": receipt.questionID, "question": receipt.question, "kind": receipt.questionKind,
                    "message": receipt.questionMessage, "resultEntryID": receipt.resultEntryID, "result": receipt.resultText, "outcome": receipt.outcome]
                let data = String(decoding: try JSONEncoder().encode(evidence), as: UTF8.self)
                Self.appendProjectEvent(&p, source: source, data: data)
            }
        }) { p in
            if p.paused {
                if p.interruptPending && receipt.phase.active && receipt.ownerPaused != true { self.interruptProjectPlacements(p) }
                self.finishProjectInterruption(p.id)
            } else { self.pumpProject(p.id) }
        }
    }

    func interruptProjectPlacements(_ project: Project) {
        for task in project.tasks where task.phase.occupiesSlot {
            guard let assignment = task.executionAssignment else { continue }
            let receipt = task.executionReceipt
            if receipt?.ownerPaused == true && receipt?.helpersStopped == true && receipt?.phase == .waiting { continue }
            requestProjectPlacement(task, request: .pause(key: assignment.key))
        }
    }

    func resumeProjectPlacements(_ id: ProjectID) {
        guard projectsEnabled, let p = store.state.projects.first(where: { $0.id == id }), !p.paused, projectRunStarts[id] != nil else { return }
        // Resume authorizes retained outputs too, including workers that already settled.
        for artifact in p.artifacts where artifact.executor != nil && artifact.state == .staged {
            startPublicationTransfer(artifact)
        }
        for task in p.tasks {
            if let receipt = task.executionReceipt { reconcileProjectPublications(receipt, task: task) }
        }
        for task in p.tasks where task.phase.occupiesSlot {
            guard let assignment = task.executionAssignment,
                  (try? validateProjectPlacement(p, host: task.destination, spaceID: task.spaceID)) != nil else { continue }
            requestProjectPlacement(task, request: task.executionReceipt == nil ? .execute(assignment) : .resume(key: assignment.key))
        }
    }
}
