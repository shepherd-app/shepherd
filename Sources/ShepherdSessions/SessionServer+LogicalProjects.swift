import Foundation
import ShepherdCore
import ShepherdProtocol

extension SessionServer {
    /// Host-owned configuration; Pause/Resume delegates to the installed owner runtime.
    public func logicalProjects(_ request: LogicalProjectsRequest) async throws -> LogicalProjectsResult {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                self.logicalProjectsOnQueue(request) { continuation.resume(with: $0) }
            }
        }
    }

    /// `systemChecked`: a `setDesigns` naming a design system has already found it in the systems' store.
    func logicalProjectsOnQueue(_ request: LogicalProjectsRequest, systemChecked: Bool = false,
                                completion: @escaping @Sendable (Result<LogicalProjectsResult, Error>) -> Void) {
        do {
            try requireStarted()
            try requireProjectsEnabled()
            if let id = request.projectID, !Project.validID(id.rawValue) {
                throw LogicalProjectsError("invalid_project", "Project ID must be a canonical lowercase UUID.")
            }
            if case .list = request { completion(.success(.projects(store.state.projects))); return }
            switch request {
            case .get, .files, .read, .designs: break
            default: try store.requireWritable()
            }
            let existing = store.state.projects.first { $0.id == request.projectID }
            if case .create(let id, let name, let goal, let spaceIDs) = request {
                // Identity, not the mutable name, makes a retry idempotent (also after edits).
                if let existing { completion(.success(.project(existing))); return }
                guard !logicalProjectCreates.contains(id) else {
                    throw LogicalProjectsError("project_busy", "This project is being created. Retry with the same ID.")
                }
                guard store.state.projects.count + logicalProjectCreates.count < Project.maximumCount else {
                    throw LogicalProjectsError("project_limit", "Workspace exceeds 32 logical projects.")
                }
                let now = Date().timeIntervalSince1970 * 1_000
                let project = Project(id: id, name: name, goal: goal,
                                      linkedSpaces: spaceIDs.map { ProjectSpaceLink(spaceID: $0, linkedAt: now) })
                try validateLogicalProject(project, replacing: nil)
                try validateLocalProjectSpaces(spaceIDs)
                logicalProjectCreates.insert(id)
                let stateURL = store.url, epoch = logicalProjectEpoch, generation = projectsGeneration
                logicalProjectFiles.async {
                    let staged = Result { try LogicalProjectDirectory.create(id: id, beside: stateURL) }
                    self.queue.async {
                        do {
                            try staged.get()
                            try self.requireStarted()
                            try self.requireProjectsEnabled()
                            guard self.logicalProjectEpoch == epoch, self.projectsGeneration == generation else {
                                throw LogicalProjectsError("conflict", "Host restarted during project creation. The directory was retained.")
                            }
                            // The rest of the workspace may have changed while disk I/O ran.
                            guard !self.store.state.projects.contains(where: { $0.id == id }) else {
                                throw LogicalProjectsError("conflict", "Project identity changed during creation.")
                            }
                            try self.validateLogicalProject(project, replacing: nil)
                            try self.validateLocalProjectSpaces(spaceIDs)
                            self.saveLogicalProjects(self.store.state.projects + [project], request: request,
                                                     result: .project(project)) { result in
                                self.logicalProjectCreates.remove(id)
                                completion(result)
                            }
                        } catch let error as ProjectValidationError {
                            self.logicalProjectCreates.remove(id)
                            completion(.failure(LogicalProjectsError("invalid_project", error.description)))
                        } catch {
                            self.logicalProjectCreates.remove(id)
                            completion(.failure(error))
                        }
                    }
                }
                return
            }
            guard var project = existing else {
                throw LogicalProjectsError("no_such_project", "Project no longer exists on this host.")
            }
            if case .get = request { completion(.success(.project(project))); return }
            if case .designs = request { projectDesigns(project, completion: completion); return }
            // The design system lives in its own store: find it there, then come back to make the change on this queue.
            if case .setDesigns(_, _, _, let system?) = request, !systemChecked {
                guard DesignPath.isSystemNamespace(system) else { throw LogicalProjectsError("no_such_design_system", "Choose a design system on this host.") }
                Task {
                    let found = await self.designSystemExists(system)
                    self.queue.async {
                        guard found else { completion(.failure(LogicalProjectsError("no_such_design_system", "That design system is no longer here."))); return }
                        self.logicalProjectsOnQueue(request, systemChecked: true, completion: completion)
                    }
                }
                return
            }
            if request.requiresProjectFiles {
                guard logicalProjectReadCount < 8 else { throw LogicalProjectsError("project_busy", "Too many artifact reads are pending.") }
                logicalProjectReadCount += 1
                let epoch = logicalProjectEpoch, stateURL = store.url, captured = project
                logicalProjectFiles.async {
                    let result = Result<LogicalProjectsResult, Error> {
                        switch request {
                        case .files(let id, let path): try LogicalProjectDirectory.files(id: id, path: path, beside: stateURL, receipts: captured.artifacts)
                        case .read(let id, let path): try LogicalProjectDirectory.read(id: id, path: path, beside: stateURL)
                        default: preconditionFailure("Artifact request required")
                        }
                    }
                    self.queue.async {
                        self.logicalProjectReadCount -= 1
                        do {
                            try self.requireStarted()
                            guard self.logicalProjectEpoch == epoch else { throw LogicalProjectsError("conflict", "Host restarted during artifact read.") }
                            guard let current = self.store.state.projects.first(where: { $0.id == captured.id }) else {
                                throw LogicalProjectsError("no_such_project", "Project no longer exists on this host.")
                            }
                            guard current == captured else { throw LogicalProjectsError("stale_project", "Project changed during artifact read. Refresh and retry.") }
                            completion(.success(try result.get()))
                        } catch { completion(.failure(error)) }
                    }
                }
                return
            }
            // An archived Project stays paused until Unarchive, which resumes it: Resume alone never brings it back.
            if case .setPaused(_, _, false) = request, project.archived {
                throw LogicalProjectsError("project_archived", "Unarchive this Project to resume it.")
            }
            // Archive is the person's Pause (the same owner-runtime stop, so threads end at a safe point and automation runs skip)
            // plus the archived flag. Unarchive clears the flag and resumes (below, after the save), so what was archived comes back running.
            let hasRuntime = onProjectRuntimeLaunch != nil
                && (project.coordinatorAgentID != nil || !project.tasks.isEmpty || !project.messages.isEmpty)
            if case .setArchived(_, let revision, true) = request, hasRuntime, !project.paused {
                let id = project.id
                Task {
                    do {
                        let paused = try await self.projectRuntime(id, expectedRevision: revision, request: .pause, byPerson: true)
                        // The stop moved the revision; the fence was this one's, checked by the pause itself.
                        self.queue.async {
                            self.logicalProjectsOnQueue(.setArchived(projectID: id, expectedRevision: self.store.state.projects.first { $0.id == id }?.revision ?? paused.revision, archived: true),
                                                        completion: completion)
                        }
                    } catch { self.queue.async { completion(.failure(error)) } }
                }
                return
            }
            if case .setPaused(_, let revision, let paused) = request, hasRuntime {
                let id = project.id
                Task {
                    let result: Result<LogicalProjectsResult, Error>
                    do { result = .success(.project(try await self.projectRuntime(id, expectedRevision: revision, request: paused ? .pause : .resume, byPerson: true))) }
                    catch { result = .failure(error) }
                    self.queue.async { completion(result) }
                }
                return
            }
            guard request.expectedRevision == project.revision else {
                throw LogicalProjectsError("stale_project", "Project changed. Refresh before trying again.")
            }
            guard project.revision < UInt64.max - 1 else {
                throw LogicalProjectsError("invalid_project", "Project revision exhausted.")
            }
            let now = Date().timeIntervalSince1970 * 1_000
            var automations: [Automation]?
            switch request {
            case .automation(_, _, let id, let action):
                var candidate = store.state
                try applyProjectAutomation(action, id: id, projectID: project.id, to: &candidate)
                automations = candidate.automations
            case .edit(_, _, let name, let goal):
                project.name = name
                project.goal = goal
            case .settings(_, _, let settings):
                guard settings.allowedHosts.allSatisfy({ project.settings.allowedHosts.contains($0) || projectEligibleHosts.contains($0) }) else {
                    throw LogicalProjectsError("invalid_host", "Choose a currently connected host binding configured on the Project owner.")
                }
                // A viewer that predates the reasoning level sends none: nil keeps the owner's, so its edit never clears it.
                var settings = settings
                settings.conversationThinking = settings.conversationThinking ?? project.settings.conversationThinking
                project.settings = settings
                if !settings.canRequestSpaceLinks {
                    for i in project.spaceProposals.indices where project.spaceProposals[i].phase == .pending {
                        project.spaceProposals[i].phase = .denied; project.spaceProposals[i].revision += 1
                    }
                }
            case .setPaused(_, _, let paused): project.paused = paused; project.pausedByPerson = paused
            case .setArchived(_, _, let archived):
                project.archived = archived
                if archived { project.paused = true; project.pausedByPerson = true }
                // Without a runtime (nothing ever ran) Unarchive resumes by clearing the pause itself; with one, the Resume below does.
                else if !hasRuntime { project.paused = false; project.pausedByPerson = false }
            case .addMemory(_, _, let id, let text, let source):
                guard !project.memory.contains(where: { $0.id == id }) else {
                    throw LogicalProjectsError("conflict", "Memory ID already exists.")
                }
                project.memory.append(ProjectMemory(id: id, text: text, source: source, createdAt: now))
            case .forgetMemory(_, _, let id):
                guard project.memory.contains(where: { $0.id == id }) else {
                    throw LogicalProjectsError("no_such_memory", "Memory entry no longer exists.")
                }
                project.memory.removeAll { $0.id == id }
            case .linkSpace(_, _, let spaceID, let host):
                let destination = host ?? .local
                try validateProjectDestination(destination, spaceID: spaceID)
                guard !project.linkedSpaces.contains(where: { $0.spaceID == spaceID && $0.destination == destination }) else {
                    throw LogicalProjectsError("conflict", "Space is already linked.")
                }
                project.linkedSpaces.append(ProjectSpaceLink(spaceID: spaceID, linkedAt: now, host: host))
            case .unlinkSpace(_, _, let spaceID, let host):
                guard project.linkedSpaces.contains(where: { $0.spaceID == spaceID && $0.destination == (host ?? .local) }) else {
                    throw LogicalProjectsError("no_such_space", "Space is not linked.")
                }
                project.linkedSpaces.removeAll { $0.spaceID == spaceID && $0.destination == (host ?? .local) }
            case .delete:
                // Revoke native artifact authority before the deletion's off-queue write.
                // A failed delete remains fail-closed; it never reopens the consumed scope.
                projectChildClosed.formUnion(currentProjectChildScope.values.filter {
                    $0.key.projectID == project.id && $0.key.ownerID == project.ownerID
                })
                if project.tasks.contains(where: { $0.executionAssignment != nil && $0.phase.occupiesSlot }) {
                    let id = project.id, revision = project.revision
                    Task {
                        do {
                            let paused = try await self.projectRuntime(id, expectedRevision: revision, request: .pause)
                            self.queue.async {
                                for task in paused.tasks where task.phase.occupiesSlot {
                                    if let assignment = task.executionAssignment { self.requestProjectPlacement(task, request: .cancel(key: assignment.key)) }
                                }
                                completion(.failure(LogicalProjectsError("project_interrupt_pending", "Executor cancellation is pending. The paused Project and its reservation are retained; retry Delete after acknowledgement or reconnect.")))
                            }
                        } catch { self.queue.async { completion(.failure(error)) } }
                    }
                    return
                }
                // A soft reference alone is not ownership: only a reciprocal coordinator
                // marker authorizes removing an agent. Ordinary workers and files survive.
                saveLogicalProjects(store.state.projects.filter { $0.id != project.id }, request: request,
                                    result: .deleted(projectID: project.id), completion: completion)
                return
            case .setDesigns(_, _, let designIDs, let system):
                try applyProjectDesigns(designIDs, system: system, to: &project, at: now)
            case .list, .get, .create, .files, .read, .designs: preconditionFailure("Handled above")
            }
            project.retireFinishedMessages()
            project.revision += 1
            try validateLogicalProject(project, replacing: project.id)
            let projects = store.state.projects.map { $0.id == project.id ? project : $0 }
            var finish = completion
            if case .setArchived(_, _, false) = request, hasRuntime {
                // Unarchive resumes. If the owner is still stopping its threads the Project stays paused (its page offers Resume).
                finish = { result in
                    guard case .success(.project(let saved)) = result else { completion(result); return }
                    Task {
                        let resumed = try? await self.projectRuntime(saved.id, expectedRevision: saved.revision, request: .resume)
                        self.queue.async { completion(.success(.project(resumed ?? saved))) }
                    }
                }
            }
            if case .setDesigns(_, _, _, let system?) = request, system != store.state.projects.first(where: { $0.id == project.id })?.designSystem {
                // A new design system restyles the designs this Project made, once it is saved (Files ▸ Change).
                let restyled = finish
                finish = { result in
                    if case .success(.project(let saved)) = result { self.queue.async { self.restyleProjectDesigns(saved, to: system) } }
                    restyled(result)
                }
            }
            saveLogicalProjects(projects, automations: automations, request: request, result: .project(project), completion: finish)
        } catch let error as ProjectValidationError {
            completion(.failure(LogicalProjectsError("invalid_project", error.description)))
        } catch let error as AutomationDraftError {
            completion(.failure(LogicalProjectsError(error.code, error.message)))
        } catch { completion(.failure(error)) }
    }

    private func saveLogicalProjects(_ projects: [Project], automations: [Automation]? = nil, request: LogicalProjectsRequest,
                                     result: LogicalProjectsResult,
                                     completion: @escaping @Sendable (Result<LogicalProjectsResult, Error>) -> Void) {
        guard logicalProjectSaveCount < 8 else {
            completion(.failure(LogicalProjectsError("project_busy", "Too many project saves are pending. Retry after they finish.")))
            return
        }
        logicalProjectSaveCount += 1
        let before = store.state, version = store.version, epoch = logicalProjectEpoch, generation = projectsGeneration, url = store.url
        var candidate = before
        candidate.projects = projects
        if let automations { candidate.automations = automations }
        Self.reconcileProjectAutomations(&candidate, before: before)
        for removed in before.projects where !projects.contains(where: { $0.id == removed.id }) {
            // Its designs stay in Designs, no longer anyone's: deleting a Project never deletes what it made.
            for i in candidate.designs.indices where candidate.designs[i].projectID == removed.id { candidate.designs[i].projectID = nil }
            if let coordinator = before.agents.first(where: { $0.id == removed.coordinatorAgentID && $0.coordinatorFor == removed.id }) {
                candidate.agents.removeAll { $0.id == coordinator.id }
                candidate.tabs.removeAll { $0.id == coordinator.tabID || $0.inspectorFor == coordinator.id }
                candidate.automations.removeAll { $0.agentID == coordinator.id }
            }
        }
        let snapshot = candidate
        logicalProjectFiles.async {
            let staged = Result { try StateStore.stageLogicalProjects(snapshot, before: before, at: url) }
            self.queue.async {
                self.logicalProjectSaveCount -= 1
                do {
                    let file = try staged.get()
                    defer { self.logicalProjectFiles.async { _ = unlink(file.url.path) } }
                    try self.requireStarted()
                    try self.requireProjectsEnabled()
                    guard self.logicalProjectEpoch == epoch, self.projectsGeneration == generation, !self.projectFolderOperation else {
                        throw LogicalProjectsError("workspace_changed", "Host restarted or a Space folder operation is in progress. Refresh and retry.")
                    }
                    if let expected = request.expectedRevision {
                        guard self.store.state.projects.first(where: { $0.id == request.projectID })?.revision == expected else {
                            throw LogicalProjectsError("stale_project", "Project changed. Refresh before trying again.")
                        }
                    }
                    if case .automation(_, _, let id, .link) = request, self.automationStarts.contains(id) {
                        throw LogicalProjectsError("conflict", "Stop the automation before linking it to a Project.")
                    }
                    try self.store.commitLogicalProjects(snapshot, version: version, staged: file)
                    self.stateDidCommit(before: before)
                    if case .project(let project) = result, let saved = self.store.state.projects.first(where: { $0.id == project.id }) {
                        completion(.success(.project(saved)))
                    } else { completion(.success(result)) }
                } catch let error as ProjectValidationError {
                    completion(.failure(LogicalProjectsError("invalid_project", error.description)))
                } catch { completion(.failure(error)) }
            }
        }
    }

    private func validateLocalProjectSpaces(_ ids: [SpaceID]) throws {
        guard ids.allSatisfy({ id in
            Project.validID(id.rawValue) && store.state.spaces.contains { $0.id == id && !$0.hidden }
        }) else {
            throw LogicalProjectsError("no_such_space", "Choose an existing visible Space on the Project owner.")
        }
    }

    private func validateLogicalProject(_ project: Project, replacing id: ProjectID?) throws {
        var candidate = store.state
        candidate.projects.removeAll { $0.id == id }
        candidate.projects.append(project)
        try candidate.validate()
    }
}
