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
    func projectTaskModel(_ model: String?, listing: ModelListing) throws -> String? {
        guard let model = model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty else { return nil }
        guard model.utf8.count <= 512, listing.models.contains(model) else {
            throw LogicalProjectsError("project_model", "Model \(model) is not available on this owner. Omit it to use the Project's thread model.")
        }
        return model
    }

    /// The person's images a coordinator attaches to one task activation, resolved against this Project's own retained conversation:
    /// each id must name one of its human messages' stored images, within one native send's limits. Their bytes reach only a thread on
    /// this owner (a remote assignment carries text alone), and only a model the catalog does not list as text-only; either refuses
    /// here rather than send the turn without the images.
    func projectAttachments(_ p: Project, ids: [UUID]?, host: ProjectHostReference, model: String?, listing: ModelListing) throws -> [ProjectAttachment]? {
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
        try requireLogicalProjectsNotRetired()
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
        var sent = false
        // An execute that never leaves must not go on holding back its snapshots.
        defer { if !sent, case .execute = request { projectPlacementExecutes.remove(request.key) } }
        guard (try? requireProjectPlacementAdmission(request)) != nil else { return }
        guard let assignment = task.executionAssignment, let transport = onProjectPlacement else { return }
        let key = assignment.key, epoch = logicalProjectEpoch
        // Coalesce hints, not mutations: Pause must overtake an in-flight execute immediately.
        if case .snapshot = request {
            guard !projectPlacementExecutes.contains(key) else { return }
            guard projectPlacementReads.insert(key).inserted else { projectPlacementAgain.insert(key); return }
        }
        if case .execute = request {
            guard let project = store.state.projects.first(where: { $0.id == key.projectID }), !project.paused,
                  projectRunStarts[project.id] != nil,
                  (try? validateProjectPlacement(project, host: task.destination, spaceID: task.spaceID)) != nil else { return }
            projectPlacementExecutes.insert(key)
        }
        sent = true
        hopToMain { transport(task.destination, request) { result in
            self.queue.async {
                guard self.logicalProjectEpoch == epoch else { return }
                if case .snapshot = request { self.projectPlacementReads.remove(key) }
                if case .execute = request { self.projectPlacementExecutes.remove(key) }
                let refusal: (code: String, message: String)?
                if case .failure(let error) = result { refusal = Self.placementRefusal(error) } else { refusal = nil }
                if case .answer = request {
                    self.changeRuntimeProject(key.projectID, { p in
                        guard let i = p.tasks.firstIndex(where: { $0.id == task.id && $0.operationID == key.operationID }) else { return }
                        switch result {
                        case .success: p.tasks[i].pendingAnswer?.phase = .delivered
                        case .failure: p.tasks[i].pendingAnswer?.phase = refusal?.code == "project_paused" ? .queued : .unknown
                        }
                    })
                }
                var refusedDefinite = false
                switch result {
                case .success(let value):
                    self.projectPlacementUnavailableSince.removeValue(forKey: key)
                    self.applyProjectExecution(value.receipt, task: task)
                    self.reconcileProjectPublications(value.receipt, task: task)
                case .failure(let error):
                    // A definite refusal was decided before anything was sent: an execute error
                    // reply, or a snapshot answer that the executor holds no receipt for this key
                    // (and none ever reached this owner, nor is its execute on the way). The task leaves its reservation now.
                    let definite: String?
                    if let refusal, case .execute = request {
                        definite = refusal.message
                    } else if let refusal, refusal.code == "no_such_execution", case .snapshot = request,
                              !self.projectPlacementExecutes.contains(key),
                              let current = self.store.state.projects.first(where: { $0.id == key.projectID })?.tasks.first(where: { $0.id == task.id && $0.operationID == key.operationID }),
                              current.executionReceipt == nil {
                        definite = current.error.map(Self.unavailableDetail) ?? refusal.message
                    } else { definite = nil }
                    if let definite {
                        refusedDefinite = true
                        self.refuseProjectPlacement(key, taskID: task.id, error: definite)
                    } else {
                        let detail = Self.executionText(NativeRedaction.projectData(String(describing: error)))
                        // A timeout/disconnect is not a refusal or free capacity. Reconnect reads
                        // this exact key. Even a missing receipt after restart never authorizes replay.
                        self.changeRuntimeProject(key.projectID, { p in
                            guard let i = p.tasks.firstIndex(where: { $0.id == task.id && $0.operationID == key.operationID }), p.tasks[i].phase.occupiesSlot else { return }
                            if case .snapshot = request, p.tasks[i].error != nil { return }
                            p.tasks[i].error = Self.unavailablePrefix + detail
                        })
                        self.noteProjectPlacementUnavailable(key, taskID: task.id)
                    }
                }
                // A refused execute left nothing there to read.
                if case .execute = request, !refusedDefinite { self.requestProjectPlacement(task, request: .snapshot(key: key, watch: true)) }
                if self.projectPlacementAgain.remove(key) != nil, !refusedDefinite { self.requestProjectPlacement(task, request: .snapshot(key: key, watch: true)) }
            }
        } }
    }

    static let unavailablePrefix = "Executor outcome unavailable; original reservation retained. "

    /// The refusal detail inside an earlier unavailable-outcome error, or the error itself.
    static func unavailableDetail(_ error: String) -> String {
        error.hasPrefix(unavailablePrefix) ? String(error.dropFirst(unavailablePrefix.count)) : error
    }

    /// A definite refusal, as opposed to a lost outcome. The owner's app completes the transport
    /// with the client connection's `rejected` error; a background host relaying through the app
    /// reads the same refusal back as a `LogicalProjectsError`. Both were decided before anything
    /// was sent. Transient codes retain the reservation instead: `execution_busy` (the same key
    /// may be sent again) and the availability codes, which a relay also uses for a lost outcome.
    static func placementRefusal(_ error: Error) -> (code: String, message: String)? {
        let transient: Set<String> = ["outcome_unknown", "execution_busy", "executor_unavailable", "app_closed"]
        switch error {
        case let error as LogicalProjectsError:
            return transient.contains(error.code) ? nil : (error.code, error.description)
        case RemoteHostClientError.rejected(let code, let message):
            return transient.contains(code) ? nil : (code, message)
        default: return nil
        }
    }

    /// Arms the bounded wait for a placement whose outcome never arrived. When it lapses with
    /// still no receipt on this owner, the reservation becomes a definite refusal instead of
    /// occupying the task (and refusing its follow-ups and resolve) forever.
    func noteProjectPlacementUnavailable(_ key: ProjectExecutionKey, taskID: ProjectTaskID) {
        guard projectPlacementUnavailableSince[key] == nil else { return }
        projectPlacementUnavailableSince[key] = Date()
        let epoch = logicalProjectEpoch, bound = projectPlacementOutcomeBound
        queue.asyncAfter(deadline: .now() + bound) {
            guard self.logicalProjectEpoch == epoch,
                  let since = self.projectPlacementUnavailableSince.removeValue(forKey: key),
                  Date().timeIntervalSince(since) >= bound,
                  let task = self.store.state.projects.first(where: { $0.id == key.projectID })?.tasks.first(where: { $0.id == taskID }),
                  task.operationID == key.operationID, task.phase.occupiesSlot, task.executionReceipt == nil else { return }
            self.refuseProjectPlacement(key, taskID: taskID,
                error: task.error.map(Self.unavailableDetail) ?? "The other Mac never confirmed this assignment; it was treated as refused so the task could move again.")
        }
    }

    /// A placement was definitely refused before anything was sent there. A follow-up returns to
    /// its prior settled turn with the refusal as its error, so the coordinator can follow up or
    /// resolve again; a first assignment fails, as an outdated executor's refusal already did.
    func refuseProjectPlacement(_ key: ProjectExecutionKey, taskID: ProjectTaskID, error: String) {
        projectPlacementUnavailableSince.removeValue(forKey: key)
        guard let task = store.state.projects.first(where: { $0.id == key.projectID })?.tasks.first(where: { $0.id == taskID }),
              task.operationID == key.operationID, task.phase.occupiesSlot else { return }
        let message = Self.executionText(error)
        if let predecessor = task.previousOperations?.last {
            revertRefusedProjectFollowUp(key, taskID: taskID, predecessor: predecessor, error: message)
            return
        }
        changeRuntimeProject(key.projectID, { p in
            guard let i = p.tasks.firstIndex(where: { $0.id == taskID && $0.operationID == key.operationID }), p.tasks[i].phase.occupiesSlot else { return }
            p.tasks[i].phase = .failed; p.tasks[i].error = message
            p.tasks[i].executionAssignment = nil; p.tasks[i].executionReceipt = nil; p.tasks[i].revision += 1
        }) { p in if !p.paused { self.pumpProject(p.id) } }
    }

    /// Returns a refused follow-up to its prior settled activation: the refused operation never
    /// reached the worker, so that prior turn is still the task's settled turn. Its prompt, model
    /// and receipt come back from the retained activation record; the refusal stays as the error
    /// and wakes the coordinator as a settled event carrying it.
    func revertRefusedProjectFollowUp(_ key: ProjectExecutionKey, taskID: ProjectTaskID, predecessor: UUID, error: String) {
        projectPlacementUnavailableSince.removeValue(forKey: key)
        let epoch = logicalProjectEpoch
        Task {
            let project: Project?
            do { project = try await self.enqueue { self.store.state.projects.first(where: { $0.id == key.projectID }) } }
            catch { return }
            guard let project, self.logicalProjectEpoch == epoch else { return }
            var prior: ProjectTask?
            do { prior = try await self.projectHistoryRead { history in try history.task(project, operation: predecessor) } }
            catch { prior = nil }
            guard self.logicalProjectEpoch == epoch else { return }
            let restored = prior?.id == taskID ? prior : nil
            let settledAt = restored?.settledAt ?? Date().timeIntervalSince1970 * 1000
            let message = Self.executionText(error)
            self.queue.async {
                guard self.logicalProjectEpoch == epoch else { return }
                self.changeRuntimeProject(key.projectID, { p in
                    guard let i = p.tasks.firstIndex(where: { $0.id == taskID && $0.operationID == key.operationID }),
                          p.tasks[i].phase.occupiesSlot || p.tasks[i].phase == .failed else { return }
                    if let restored {
                        p.tasks[i].prompt = restored.prompt
                        p.tasks[i].model = restored.model
                        p.tasks[i].thinking = restored.thinking
                        p.tasks[i].attachments = restored.attachments
                        p.tasks[i].previousOperations = restored.previousOperations
                        p.tasks[i].workerSessionID = restored.workerSessionID
                        p.tasks[i].nativeDeliveryID = restored.nativeDeliveryID
                        p.tasks[i].childScopeEpoch = restored.childScopeEpoch
                        p.tasks[i].briefReceipt = restored.briefReceipt
                        // A retained receipt requires its assignment (Project validation); the
                        // prior activation's pair comes back together.
                        p.tasks[i].executionAssignment = restored.executionAssignment
                        p.tasks[i].executionReceipt = restored.executionReceipt
                    } else {
                        var previous = p.tasks[i].previousOperations ?? []
                        if previous.last == predecessor { previous.removeLast() }
                        p.tasks[i].previousOperations = previous.isEmpty ? nil : previous
                    }
                    p.tasks[i].operationID = predecessor
                    if restored == nil { p.tasks[i].executionReceipt = nil; p.tasks[i].executionAssignment = nil }
                    p.tasks[i].question = nil; p.tasks[i].pendingAnswer = nil
                    p.tasks[i].phase = .settled; p.tasks[i].settledAt = settledAt
                    p.tasks[i].error = message; p.tasks[i].revision += 1
                    let source = ProjectEventSource(kind: .settled, taskID: taskID, operationID: predecessor,
                        workerAgentID: p.tasks[i].workerAgentID, sessionID: p.tasks[i].workerSessionID)
                    let evidence = ["outcome": message, "refusedOperationID": key.operationID.uuidString]
                    let data = String(decoding: try JSONEncoder().encode(evidence), as: UTF8.self)
                    Self.appendProjectEvent(&p, source: source, data: data)
                }) { p in if !p.paused { self.pumpProject(p.id) } }
            }
        }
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
        if (receipt.phase == .failed || receipt.phase == .cancelled), receipt.matchedUserEntryID == nil,
           let predecessor = receipt.previousOperationID {
            // Refused before the prompt was sent: the prior turn is still this task's settled
            // turn, so it returns there with the refusal instead of failing terminally.
            revertRefusedProjectFollowUp(assignment.key, taskID: task.id, predecessor: predecessor,
                error: receipt.outcome ?? "The other Mac refused this follow-up before sending it.")
            return
        }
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
