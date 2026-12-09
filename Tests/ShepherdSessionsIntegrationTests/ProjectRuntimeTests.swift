import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

@Suite("Owner-local Project runtime", .integrationTimeLimit)
struct ProjectRuntimeTests {
    final class Rig: @unchecked Sendable {
        let host: ScratchServer
        let agents = Locked<[AgentID: PiAgent]>([:])
        let heldWorkerPreparation = Locked<(() -> Void)?>(nil)
        /// `host` and `pi`: an existing server, and the command line and environment its agents' pi starts with in place of
        /// the stub's (a real engine's, `EngineThreadTests`).
        init(dir: URL? = nil, projectsEnabled: Bool = true, holdWorkerPreparation: Bool = false,
             modelCatalog: @escaping SessionServer.ModelCatalog = { ScratchServer.standInModels },
             host existing: ScratchServer? = nil,
             pi: (@Sendable (ProjectRuntimeLaunch) throws -> (command: [String], env: [String: String]))? = nil) throws {
            host = try existing ?? ScratchServer(dir: dir, modelCatalog: modelCatalog)
            host.server.setProjectsEnabled(projectsEnabled)
            let host = host, agents = agents, preparation = heldWorkerPreparation
            host.server.onProjectRuntimeLaunch = { launch, done in
                Task {
                    do {
                        let existing = host.server.state.agents.first { $0.id == launch.agentID }
                        let oldTab = host.server.state.tabs.first { $0.id == existing?.tabID }
                        let pane = oldTab?.layout.leaves.first ?? LeafPane(cwd: launch.cwd, agentID: launch.agentID)
                        let tab = oldTab ?? Tab(spaceID: launch.spaceID, order: 0, layout: .leaf(pane))
                        let agent = existing ?? Agent(id: launch.agentID, name: launch.name, spaceID: launch.spaceID, tabID: tab.id,
                                          paneID: pane.id, coordinatorFor: launch.coordinator ? launch.projectID : nil)
                        if existing == nil { try await host.server.addAgent(agent, withTab: tab) }
                        let log = host.dir.appendingPathComponent("\(agent.id).log")
                        let line = try pi?(launch) ?? (command: StubPi.command, env: ["STUB_PI_LOG": log.path, "STUB_PI_SESSION_ID": agent.id.rawValue])
                        let session = try await host.server.createSession(params: .init(cwd: launch.cwd, command: line.command,
                            env: line.env.merging(["SHEPHERD_AGENT_ID": agent.id.rawValue,
                                  "SHEPHERD_SOCKET": host.socketPath,
                                  "SHEPHERD_PROJECT_CONTEXT": "{\"projectID\":\"\(launch.projectID)\"}"]) { _, rig in rig }, runtime: .rpc))
                        try await host.server.updatePaneSession(tabID: tab.id, paneID: pane.id, sessionID: session.id)
                        agents.withValue { $0[agent.id] = PiAgent(host: host, agent: agent, sessionID: session.id, log: log) }
                        if holdWorkerPreparation && !launch.coordinator {
                            try await host.server.enqueue {
                                let thread = try #require(host.server.rpcThread(forAgent: agent.id))
                                thread.beforePrompt = { done in preparation.withValue { $0 = done } }
                            }
                        }
                        done(.success(agent.id))
                    } catch { done(.failure(error)) }
                }
            }
        }
        func stop() { host.server.onProjectRuntimeLaunch = nil; host.stop() }
        /// `source`: the Space's folder, the server's own folder unless given. A worker can't publish from the server's
        /// folder (its state lives there), so a test that publishes passes a scratch directory of its own.
        func create(source: URL? = nil) async throws -> Project {
            let space = Space(name: "Source", path: (source ?? host.dir).path)
            try await host.server.addSpace(space)
            guard case .project(let project) = try await host.server.logicalProjects(.create(projectID: .init(), name: "Project", goal: "Assigned work", linkedSpaceIDs: [space.id])) else { throw WireError("Project missing") }
            return project
        }
        func perform(_ id: ProjectID, _ request: ProjectRuntimeRequest) async throws -> Project {
            // Native events can advance the revision while a staged write runs; retain the
            // same operation/payload and retry only a definite stale/busy refusal.
            for _ in 0..<32 {
                let project = try #require(host.server.state.projects.first { $0.id == id })
                do { return try await host.server.projectRuntime(id, expectedRevision: project.revision, request: request) }
                catch let error as LogicalProjectsError where ["stale_project", "workspace_changed", "project_busy"].contains(error.code) { continue }
            }
            throw WireError("Project revision did not settle")
        }
    }

    @Test func firstMessageCreatesOneHiddenCoordinatorAndOperationRetryNeverResends() async throws {
        let rig = try Rig(); defer { rig.stop() }
        let project = try await rig.create()
        #expect(rig.host.server.state.agents.isEmpty)
        let operation = UUID()
        let sent = try await rig.perform(project.id, .message(operationID: operation, text: "hello"))
        let id = try #require(sent.coordinatorAgentID)
        try await eventually("coordinator's real prompt") { rig.agents.current[id]?.stdin("prompt").count == 1 }
        let coordinator = try #require(rig.host.server.state.agents.first { $0.id == id })
        #expect(coordinator.coordinatorFor == project.id)
        #expect(rig.host.server.state.spaces.first { $0.id == coordinator.spaceID }?.holdsProjects == true)
        #expect(rig.host.server.state.withoutProjectCoordinators.agents.isEmpty)
        #expect(!ProjectSettingsStore.directories(in: rig.host.server.state).contains { $0.0.contains("logical-projects") })
        _ = try await rig.host.server.projectRuntime(project.id, expectedRevision: project.revision,
                                                     request: .message(operationID: operation, text: "must not resend"))
        #expect(rig.agents.current[id]?.stdin("prompt").count == 1)
        let pi = try #require(rig.agents.current[id]), snapshot = try await pi.ready()
        await #expect(throws: RemoteHostClientError.self) { try await pi.send("bypass", from: snapshot) }
        let client = try ExtensionClient(path: rig.host.socketPath)
        try client.send(.spawnAgent(id: 5, agentID: id, cwd: rig.host.dir.path, prompt: "bypass"))
        guard case .error(5, "project_scope", _) = try client.readReply() else { Issue.record("Expected project scope refusal"); return }
        try client.send(.childScope(id: 7, agentID: id, sessionID: snapshot.piSessionID, userTimestamp: nil))
        guard case .error(7, "project_scope", _) = try client.readReply() else { Issue.record("Coordinator admitted helpers"); return }
        try client.send(.helloAgent(agentID: id))
        try client.send(.createAutomation(id: 6, name: "Bypass", prompt: "loop", cwd: rig.host.dir.path, enabled: true, start: true))
        guard case .error(6, "project_scope", _) = try client.readReply() else { Issue.record("Expected automation refusal without a speaksFor field"); return }
    }

    @Test(arguments: [false, true])
    func coordinatorLaunchFailurePreservesQueuedDeliveryAndOnlyRetiresUncreatedAgents(persistAgent: Bool) async throws {
        let rig = try Rig(); defer { rig.stop() }
        let launcher = try #require(rig.host.server.onProjectRuntimeLaunch)
        let held = Locked<(ProjectRuntimeLaunch, @Sendable (Result<AgentID, Error>) -> Void)?>(nil)
        rig.host.server.onProjectRuntimeLaunch = { launch, done in held.withValue { $0 = (launch, done) } }
        let project = try await rig.create()
        do {
            _ = try await rig.host.server.projectConversation(project.id, request: .snapshot())
            Issue.record("An unopened Project has no conversation")
        } catch let error as LogicalProjectsError { #expect(error.code == "no_conversation") }

        let operation = UUID()
        let sent = try await rig.perform(project.id, .message(operationID: operation, text: "hello"))
        let reserved = try #require(sent.coordinatorAgentID)
        try await eventually("coordinator launch held before persistence") { held.current != nil }
        let (launch, done) = try #require(held.current)
        #expect(launch.agentID == reserved)
        #expect(rig.host.server.state.agents.isEmpty)
        let pending = try await rig.host.server.projectConversation(project.id, request: .snapshot())
        #expect(pending.failureCode == NativeThreadCode.starting)
        do {
            _ = try await rig.host.server.nativeThread(agentID: reserved, request: .snapshot())
            Issue.record("An ordinary native request must refuse the nonexistent Agent")
        } catch RemoteHostClientError.rejected(let code, let message) {
            #expect(code == NativeThreadCode.unavailable && message == "The agent no longer exists.")
        }

        if persistAgent {
            let pane = LeafPane(cwd: launch.cwd, agentID: reserved)
            let tab = Tab(spaceID: launch.spaceID, order: 0, layout: .leaf(pane))
            let agent = Agent(id: reserved, name: launch.name, spaceID: launch.spaceID, tabID: tab.id,
                              paneID: pane.id, coordinatorFor: project.id)
            try await rig.host.server.addAgent(agent, withTab: tab)
        }
        done(.failure(WireError("launch refused")))
        try await eventually("failed coordinator paused and reservation reconciled") {
            guard let p = rig.host.server.state.projects.first else { return false }
            return p.paused && !p.interruptPending && p.coordinatorAgentID == (persistAgent ? reserved : nil)
        }
        let failed = try #require(rig.host.server.state.projects.first)
        #expect(failed.messages.count == 1)
        #expect(failed.messages.first?.id == operation && failed.messages.first?.phase == .queued)
        #expect(rig.host.server.state.agents.map(\.id) == (persistAgent ? [reserved] : []))
        #expect(await rig.host.server.listSessions().isEmpty)
        let retainedAgent = rig.host.server.state.agents.first
        if !persistAgent {
            do {
                _ = try await rig.host.server.projectConversation(project.id, request: .snapshot())
                Issue.record("A failed uncreated reservation is not still starting")
            } catch let error as LogicalProjectsError { #expect(error.code == "no_conversation") }
        }

        rig.host.server.onProjectRuntimeLaunch = launcher
        _ = try await rig.perform(project.id, .resume)
        try await eventually("original queued operation delivered after explicit resume") {
            rig.host.server.state.projects.first?.messages.first?.phase == .delivered
        }
        let resumed = try #require(rig.host.server.state.projects.first)
        let coordinator = try #require(resumed.coordinatorAgentID)
        #expect(persistAgent ? coordinator == reserved : coordinator != reserved)
        #expect(rig.host.server.state.agents.map(\.id) == [coordinator])
        if let retainedAgent {
            #expect(rig.host.server.state.agents.first?.tabID == retainedAgent.tabID)
            #expect(rig.host.server.state.agents.first?.paneID == retainedAgent.paneID)
        }
        #expect(resumed.messages.count == 1 && resumed.messages.first?.id == operation)
        let pi = try #require(rig.agents.current[coordinator])
        #expect(pi.stdin("prompt").count == 1)
        _ = try await rig.perform(project.id, .message(operationID: operation, text: "hello"))
        #expect(pi.stdin("prompt").count == 1, "retrying the original operation never sends it twice")
    }

    @Test func delayedCoordinatorFailureFencesConcurrentMessagesAndTheNextMessageGetsFreshRunBounds() async throws {
        let rig = try Rig(); defer { rig.stop() }
        let launcher = try #require(rig.host.server.onProjectRuntimeLaunch)
        let held = Locked<(ProjectRuntimeLaunch, @Sendable (Result<AgentID, Error>) -> Void)?>(nil)
        let launches = Locked(0)
        rig.host.server.onProjectRuntimeLaunch = { launch, done in
            launches.withValue { $0 += 1 }
            held.withValue { $0 = (launch, done) }
        }
        let project = try await rig.create(), original = UUID(), concurrent = UUID()
        _ = try await rig.perform(project.id, .message(operationID: original, text: "hello"))
        try await eventually("held coordinator launch") { held.current != nil }
        let (launch, done) = try #require(held.current)
        let gate = DispatchSemaphore(value: 0), entered = Locked(false)
        defer { gate.signal() }
        rig.host.server.logicalProjectFiles.async { entered.withValue { $0 = true }; gate.wait() }
        try await eventually("failure persistence held") { entered.current }
        let expiredStart = Date().addingTimeInterval(-600)
        try await rig.host.server.enqueue {
            rig.host.server.projectRunStarts[project.id] = expiredStart
        }
        done(.failure(WireError("launch refused")))
        try await eventually("failure synchronously revokes run but retains launch fence") {
            try await rig.host.server.enqueue {
                rig.host.server.projectRunStarts[project.id] == nil
                    && rig.host.server.projectLaunches.contains(launch.agentID)
                    && rig.host.server.projectRuntimeWriterBusy
            }
        }
        do {
            _ = try await rig.host.server.projectConversation(project.id, request: .snapshot())
            Issue.record("A failed launch waiting for persistence is not starting")
        } catch let error as LogicalProjectsError { #expect(error.code == "no_conversation") }
        let message = Task { try await rig.perform(project.id, .message(operationID: concurrent, text: "second")) }
        try await eventually("concurrent message waits behind failure") {
            try await rig.host.server.enqueue { !rig.host.server.projectRuntimeWriters.isEmpty }
        }
        try await rig.host.server.enqueue { rig.host.server.pumpProject(project.id) }
        #expect(launches.current == 1, "nothing relaunches while the failure is still being saved")
        // The concurrent message lands only after the failure is saved: a person's message restarts the stopped Project, with fresh
        // run bounds, and both retained operations are delivered once.
        rig.host.server.onProjectRuntimeLaunch = launcher
        gate.signal()
        _ = try await message.value
        #expect(rig.host.server.state.projects.first?.messages.map(\.id) == [original, concurrent])
        let started = try await rig.host.server.enqueue { rig.host.server.projectRunStarts[project.id] }
        #expect(try #require(started) > expiredStart)
        try await eventually("both retained operations delivered once after the restart") {
            rig.host.server.state.projects.first?.messages.allSatisfy { $0.phase == .delivered } == true
        }
        let id = try #require(rig.host.server.state.projects.first?.coordinatorAgentID)
        #expect(try #require(rig.agents.current[id]).stdin("prompt").count == 2)
    }

    @Test func lateCoordinatorLaunchFailureRetainsEstablishedNativeHistory() async throws {
        let rig = try Rig(); defer { rig.stop() }
        let launcher = try #require(rig.host.server.onProjectRuntimeLaunch)
        let held = Locked<(@Sendable (Result<AgentID, Error>) -> Void)?>(nil)
        rig.host.server.onProjectRuntimeLaunch = { launch, done in
            launcher(launch) { result in
                if case .success = result { held.withValue { $0 = done } }
                else { done(result) }
            }
        }
        let project = try await rig.create(), operation = UUID()
        let sent = try await rig.perform(project.id, .message(operationID: operation, text: "hello"))
        let id = try #require(sent.coordinatorAgentID)
        try await eventually("native conversation established before launch completion") {
            held.current != nil && rig.host.server.state.projects.first?.messages.first?.phase == .delivered
        }
        let pi = try #require(rig.agents.current[id])
        let before = try await pi.snapshot("settled native history") { !$0.running && !$0.messages.isEmpty }
        let agent = try #require(rig.host.server.state.agents.first)
        let done = try #require(held.current)
        done(.failure(WireError("late launch failure")))
        try await eventually("late launch failure pauses with coordinator retained") {
            rig.host.server.state.projects.first?.paused == true
        }
        #expect(rig.host.server.state.projects.first?.coordinatorAgentID == id)
        #expect(rig.host.server.state.agents.first?.tabID == agent.tabID)
        let result = try await rig.host.server.projectConversation(project.id, request: .snapshot())
        guard case .snapshot(let after) = result else { Issue.record("Native history was not retained"); return }
        #expect(after.piSessionID == before.piSessionID && after.generation == before.generation)
        #expect(after.messages == before.messages)
        #expect(rig.host.server.state.projects.first?.messages.first?.id == operation)
        #expect(pi.stdin("prompt").count == 1)
    }

    @Test func lateCoordinatorFailureInterruptsItsActiveTurnAndResumeWaitsForAcknowledgement() async throws {
        let rig = try Rig(); defer { rig.stop() }
        let launcher = try #require(rig.host.server.onProjectRuntimeLaunch)
        let held = Locked<(ProjectRuntimeLaunch, @Sendable (Result<AgentID, Error>) -> Void)?>(nil)
        rig.host.server.onProjectRuntimeLaunch = { launch, done in
            launcher(launch) { result in
                if case .success = result { held.withValue { $0 = (launch, done) } }
                else { done(result) }
            }
        }
        let project = try await rig.create(), operation = UUID()
        let sent = try await rig.perform(project.id, .message(operationID: operation, text: "tools:1"))
        let id = try #require(sent.coordinatorAgentID)
        try await eventually("active coordinator before launch completion") {
            held.current != nil && rig.host.server.state.projects.first?.messages.first?.phase == .delivered
        }
        let pi = try #require(rig.agents.current[id])
        let before = try await pi.snapshot("active native turn") { $0.running && !$0.messages.isEmpty }
        let (launch, done) = try #require(held.current)
        let refusal = URL(fileURLWithPath: launch.cwd).appendingPathComponent("refuse-abort")
        try Data().write(to: refusal)
        done(.failure(WireError("late launch failure")))
        try await eventually("failure requests native interruption but cannot claim its acknowledgement") {
            let p = rig.host.server.state.projects.first
            return p?.paused == true && p?.interruptPending == true && pi.stdin("abort").count == 1
        }
        do {
            let current = try #require(rig.host.server.state.projects.first)
            _ = try await rig.host.server.projectRuntime(project.id, expectedRevision: current.revision, request: .resume)
            Issue.record("Resume must wait for interruption acknowledgement")
        } catch let error as LogicalProjectsError { #expect(error.code == "project_busy") }
        #expect(rig.host.server.state.projects.first?.coordinatorAgentID == id)
        try FileManager.default.removeItem(at: refusal)
        _ = try await rig.perform(project.id, .pause)
        try await eventually("explicit Pause retries and acknowledges native interruption") {
            rig.host.server.state.projects.first?.interruptPending == false && pi.stdin("abort").count == 2
        }
        let after = try await pi.snapshot("interrupted coordinator retains its conversation") { !$0.running }
        #expect(after.piSessionID == before.piSessionID && after.generation == before.generation)
        #expect(Set(before.messages.map(\.entryID)).isSubset(of: Set(after.messages.map(\.entryID))))
        #expect(rig.host.server.state.projects.first?.messages.first?.id == operation)
        #expect(pi.stdin("prompt").count == 1)
        _ = try await rig.perform(project.id, .resume)
        #expect(rig.host.server.state.projects.first?.paused == false)
        #expect(pi.stdin("prompt").count == 1, "Resume never replays the consumed Project operation")
    }

    @Test func projectMessagesWaitForTheCoordinatorsActualTurnToSettle() async throws {
        let rig = try Rig(); defer { rig.stop() }
        let project = try await rig.create()
        let sent = try await rig.perform(project.id, .message(operationID: UUID(), text: "slow"))
        let id = try #require(sent.coordinatorAgentID)
        try await eventually("coordinator launched") { rig.agents.current[id] != nil }
        let pi = try #require(rig.agents.current[id])
        _ = try await pi.snapshot("coordinator active") { $0.running }
        _ = try await rig.perform(project.id, .message(operationID: UUID(), text: "second assigned message"))
        #expect(pi.stdin("prompt").count == 1)
        let directory = rig.host.dir.appendingPathComponent("logical-projects/\(project.id)")
        for pause in [1, 2] { FileManager.default.createFile(atPath: directory.appendingPathComponent("continue-\(pause)").path, contents: nil) }
        try await eventually("second project message delivered") { pi.stdin("prompt").count == 2 }
        #expect(rig.agents.current.count == 1)
    }

    /// A Project has no thread limit: eight assignments (more than the old limit's six) all start together, none waits.
    @Test func everyAssignmentStartsAtOnceAndResolveWaitsForActualSettlement() async throws {
        let rig = try Rig(); defer { rig.stop() }
        let project = try await rig.create(), space = try #require(project.linkedSpaces.first?.spaceID)
        for i in 0..<8 { _ = try await rig.perform(project.id, .assign(operationID: UUID(), spaceID: space, title: "Task \(i)", prompt: "slow")) }
        try await eventually("eight native workers") { rig.agents.current.count == 8 && rig.agents.current.values.allSatisfy { $0.stdin("prompt").count == 1 } }
        let state = try #require(rig.host.server.state.projects.first)
        #expect(state.tasks.filter { $0.phase.occupiesSlot }.count == 8)
        #expect(!state.tasks.contains { $0.phase == .queued })
        await #expect(throws: LogicalProjectsError.self) { try await rig.perform(project.id, .resolve(taskID: state.tasks[0].id)) }
        for pi in rig.agents.current.values { pi.release(1); pi.release(2) }
        try await eventually("settled tasks") { rig.host.server.state.projects.first?.tasks.allSatisfy { $0.phase == .settled } == true }
        let settled = try #require(rig.host.server.state.projects.first)
        #expect(settled.tasks.allSatisfy { $0.settledAt != nil })
        let resolved = try await rig.perform(project.id, .resolve(taskID: settled.tasks[0].id))
        #expect(resolved.tasks[0].phase == .resolved)
        do {
            _ = try await rig.perform(project.id, .reopen(taskID: settled.tasks[0].id))
            Issue.record("Resolved tasks must be terminal, including the legacy owner reopen route")
        } catch let error as LogicalProjectsError {
            #expect(error.code == "task_resolved" && error.description.contains("project_assign"))
        }
        #expect(rig.host.server.state.projects.first == resolved)
    }

    @Test func thePersonsPauseHoldsMessagesAcrossARestartAndOnlyResumeDeliversThem() async throws {
        let rig = try Rig()
        let project = try await rig.create()
        let sent = try await rig.perform(project.id, .message(operationID: UUID(), text: "slow"))
        let coordinator = try #require(sent.coordinatorAgentID)
        try await eventually("coordinator running") { rig.agents.current[coordinator]?.stdin("prompt").count == 1 }
        let pi = try #require(rig.agents.current[coordinator])
        _ = try await pi.snapshot("coordinator active") { $0.running }
        try await eventually("revision-fenced Pause") {
            guard let before = rig.host.server.state.projects.first else { return false }
            return (try? await rig.host.server.logicalProjects(.setPaused(projectID: project.id, expectedRevision: before.revision, paused: true))) != nil
        }
        #expect(rig.host.server.state.projects.first?.pausedByPerson == true)
        try await eventually("native abort acknowledgement") { rig.agents.current[coordinator]?.stdin("abort").count ?? 0 > 0 }
        try await eventually("safe pause acknowledgement") { rig.host.server.state.projects.first?.interruptPending == false }
        // A message while the person has it paused is kept, not delivered, and does not restart the Project.
        _ = try await rig.perform(project.id, .message(operationID: UUID(), text: "after pause"))
        let held = try #require(rig.host.server.state.projects.first)
        #expect(held.paused && held.pausedByPerson)
        #expect(held.messages.contains { $0.text == "after pause" && $0.phase == .queued })
        #expect(rig.agents.current[coordinator]?.stdin("prompt").count == 1)

        // A restart keeps it paused, with the message still waiting.
        rig.host.server.onProjectRuntimeLaunch = nil
        rig.host.stop(keepFiles: true)
        let again = try Rig(dir: rig.host.dir); defer { again.stop() }
        let saved = try #require(again.host.server.state.projects.first)
        #expect(saved.paused && saved.pausedByPerson, "a paused Project stays paused across a restart")
        #expect(saved.messages.contains { $0.text == "after pause" && $0.phase == .queued })
        #expect(again.agents.current.isEmpty, "nothing starts while paused")

        // Resume alone delivers it.
        try await eventually("revision-fenced Resume") {
            guard let before = again.host.server.state.projects.first else { return false }
            return (try? await again.host.server.logicalProjects(.setPaused(projectID: project.id, expectedRevision: before.revision, paused: false))) != nil
        }
        #expect(again.host.server.state.projects.first.map { !$0.paused && !$0.pausedByPerson } == true)
        try await eventually("the held message is delivered after Resume") { again.agents.current[coordinator]?.stdin("prompt").count == 1 }
    }

    @Test func archiveStopsARunningProjectLikeThePersonsPauseAndUnarchiveResumesIt() async throws {
        let rig = try Rig(); defer { rig.stop() }
        let project = try await rig.create()
        let sent = try await rig.perform(project.id, .message(operationID: UUID(), text: "slow"))
        let coordinator = try #require(sent.coordinatorAgentID)
        try await eventually("coordinator running") { rig.agents.current[coordinator]?.stdin("prompt").count == 1 }
        let pi = try #require(rig.agents.current[coordinator])
        _ = try await pi.snapshot("coordinator active") { $0.running }
        // Native events move the revision while the coordinator runs, so the fence is retried against the owner's latest.
        let attempt = Locked<(before: Project, archived: Project)?>(nil)
        try await eventually("revision-fenced Archive") {
            guard let before = rig.host.server.state.projects.first,
                  case .project(let archived)? = try? await rig.host.server.logicalProjects(.setArchived(projectID: project.id, expectedRevision: before.revision, archived: true))
            else { return false }
            attempt.withValue { $0 = (before, archived) }
            return true
        }
        let (before, archived) = try #require(attempt.withValue { $0 })
        #expect(archived.archived && archived.paused && archived.pausedByPerson && archived.revision > before.revision)
        // A stale fence is refused, and the stop is the ordinary one: the coordinator is aborted at a safe point.
        do {
            _ = try await rig.host.server.logicalProjects(.setArchived(projectID: project.id, expectedRevision: before.revision, archived: false))
            Issue.record("Expected a stale refusal")
        } catch let error as LogicalProjectsError { #expect(error.code == "stale_project") }
        try await eventually("native abort acknowledgement") { rig.agents.current[coordinator]?.stdin("abort").count ?? 0 > 0 }
        try await eventually("safe pause acknowledgement") { rig.host.server.state.projects.first?.interruptPending == false }
        #expect(rig.host.server.state.projects.first?.archived == true)
        // Nothing is delivered or queued while archived.
        do {
            _ = try await rig.perform(project.id, .message(operationID: UUID(), text: "while archived"))
            Issue.record("An archived Project takes no message")
        } catch let error as LogicalProjectsError { #expect(error.code == "project_archived") }
        #expect(rig.host.server.state.projects.first?.messages.contains { $0.text == "while archived" } == false)

        let current = try #require(rig.host.server.state.projects.first)
        guard case .project(let restored) = try await rig.host.server.logicalProjects(.setArchived(projectID: project.id, expectedRevision: current.revision, archived: false)) else {
            Issue.record("Expected the unarchived project"); return
        }
        #expect(!restored.archived && !restored.paused && !restored.pausedByPerson)
        #expect(rig.host.server.state.projects.first.map { !$0.archived && !$0.paused } == true)
    }

    @Test func aStopTheRuntimeMadeEndsWithThePersonsNextMessage() async throws {
        let rig = try Rig(); defer { rig.stop() }
        let project = try await rig.create()
        let sent = try await rig.perform(project.id, .message(operationID: UUID(), text: "first"))
        let coordinator = try #require(sent.coordinatorAgentID)
        try await eventually("coordinator prompted") { rig.agents.current[coordinator]?.stdin("prompt").count == 1 }
        _ = try await rig.perform(project.id, .pause)
        #expect(rig.host.server.state.projects.first?.pausedByPerson == false)
        try await eventually("safe pause acknowledgement") { rig.host.server.state.projects.first?.interruptPending == false }
        _ = try await rig.perform(project.id, .message(operationID: UUID(), text: "go on"))
        #expect(rig.host.server.state.projects.first?.paused == false)
        try await eventually("the message restarts and is delivered") { rig.agents.current[coordinator]?.stdin("prompt").count == 2 }
    }

    @Test func restartSettlesInterruptedLocalWorkersWithoutPausingAndDeletionPreservesOrdinaryThreads() async throws {
        let rig = try Rig()
        let project = try await rig.create(), space = try #require(project.linkedSpaces.first?.spaceID)
        _ = try await rig.perform(project.id, .assign(operationID: UUID(), spaceID: space, title: "Work", prompt: "hang"))
        try await eventually("worker prompt") { rig.agents.current.values.first?.stdin("prompt").count == 1 }
        let worker = try #require(rig.agents.current.values.first?.agent.id)
        rig.host.server.onProjectRuntimeLaunch = nil
        rig.host.stop(keepFiles: true)
        let restarted = try ScratchServer(dir: rig.host.dir); defer { restarted.stop() }
        restarted.server.setProjectsEnabled(true)
        let saved = try #require(restarted.server.state.projects.first)
        // The worker's pi died with the app: its task settles as interrupted (freeing its slot for a follow-up), and nothing pauses.
        #expect(!saved.paused && saved.tasks.first?.phase == .settled)
        #expect(saved.tasks.first?.error?.contains("Interrupted") == true)
        #expect(await restarted.server.listSessions().isEmpty)
        _ = try await restarted.server.logicalProjects(.delete(projectID: project.id, expectedRevision: saved.revision))
        #expect(restarted.server.state.agents.contains { $0.id == worker })
        #expect(FileManager.default.fileExists(atPath: restarted.dir.appendingPathComponent("logical-projects/\(project.id)").path))
    }

    /// A restart that cuts off a running worker turn leaves the coordinator a durable worker event and, once the host serves again,
    /// wakes it with that event so it can follow up. A task the restart cut off too many times in a row wakes no one.
    @Test(arguments: [false, true])
    func aRestartThatCutsOffAWorkerTurnWakesTheCoordinatorWithItsEvent(atLimit: Bool) async throws {
        let rig = try Rig()
        let project = try await rig.create(), space = try #require(project.linkedSpaces.first?.spaceID)
        let coordinator = try #require(try await rig.perform(project.id, .message(operationID: UUID(), text: "start")).coordinatorAgentID)
        try await eventually("coordinator prompted") { rig.agents.current[coordinator]?.stdin("prompt").count == 1 }
        _ = try await rig.perform(project.id, .assign(operationID: UUID(), spaceID: space, title: "Work", prompt: "hang"))
        try await eventually("worker prompt") { rig.agents.current.values.contains { $0.agent.id != coordinator && $0.stdin("prompt").count == 1 } }
        let task = try #require(rig.host.server.state.projects.first?.tasks.first)
        if atLimit {
            try await rig.host.server.enqueue {
                try rig.host.server.store.update { state in state.projects[0].tasks[0].restartInterruptions = ProjectTask.restartWakeLimit }
            }
        }
        rig.host.server.onProjectRuntimeLaunch = nil
        rig.host.stop(keepFiles: true)

        let restarted = try Rig(dir: rig.host.dir); defer { restarted.stop() }
        let saved = try #require(restarted.host.server.state.projects.first)
        let count = atLimit ? ProjectTask.restartWakeLimit + 1 : 1
        #expect(saved.tasks.first?.phase == .settled && saved.tasks.first?.restartInterruptions == count)
        let events = saved.messages.filter { $0.source?.taskID == task.id && $0.source?.operationID == task.operationID }
        #expect(events.count == 1 && events.first?.phase == .queued && events.first?.source?.kind == .settled)
        #expect(events.first?.text.contains("interrupted by a Shepherd restart") == true)
        #expect(events.first?.text.contains("\"consecutiveInterruptions\":\(count)") == true)
        // Nothing runs until the host is serving and wakes it.
        #expect(restarted.agents.current.isEmpty)

        await restarted.host.server.wakeProjectsInterruptedByRestart()
        if atLimit {
            #expect(try await restarted.host.server.enqueue { restarted.host.server.projectRunStarts[project.id] } == nil)
            #expect(restarted.agents.current.isEmpty, "Past the limit the event waits for the person's next message")
            return
        }
        try await eventually("the coordinator is woken with the interruption event") {
            restarted.agents.current[coordinator]?.stdin("prompt").contains { ($0["message"] as? String)?.contains("interrupted by a Shepherd restart") == true } == true
        }
        // The worker is not restarted by the wake: only the coordinator's follow-up continues it.
        #expect(restarted.agents.current[task.workerAgentID] == nil)
        // The wake happens once per restart.
        #expect(try await restarted.host.server.enqueue { restarted.host.server.projectRestartWakes.isEmpty })
    }

    /// A restart that cuts off the coordinator's own turn while it reviews a worker event puts that event back in the queue: the
    /// woken coordinator receives it once more under a fresh delivery, and a later restart, with that review finished, sends nothing.
    @Test func aRestartThatCutsOffTheCoordinatorsReviewRedeliversTheEventOnce() async throws {
        let rig = try Rig()
        let project = try await rig.create(), space = try #require(project.linkedSpaces.first?.spaceID)
        let folder = rig.host.dir.appendingPathComponent("logical-projects/\(project.id.rawValue)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // The coordinator's first worker event holds its turn open; any later one is an ordinary short turn.
        try JSONSerialization.data(withJSONObject: ["events": [[["wait": "never", "timeout": 60]]]])
            .write(to: folder.appendingPathComponent("project-script.json"))
        let coordinator = try #require(try await rig.perform(project.id, .message(operationID: UUID(), text: "start")).coordinatorAgentID)
        _ = try await rig.perform(project.id, .assign(operationID: UUID(), spaceID: space, title: "Quick", prompt: "hello"))
        let isEvent = { (prompt: [String: Any]) in (prompt["message"] as? String)?.contains("Worker event") == true }
        try await eventually("the coordinator's review of the settled event is under way") {
            rig.host.server.state.projects.first?.messages.contains { $0.source?.kind == .settled && $0.phase == .delivered && $0.coordinatorTurnOpen == true } == true
        }
        let event = try #require(rig.host.server.state.projects.first?.messages.first { $0.source?.kind == .settled })
        let oldDelivery = event.nativeDeliveryID ?? event.id
        let reviewsBefore = try #require(rig.agents.current[coordinator]).stdin("prompt").filter(isEvent).count
        rig.host.server.onProjectRuntimeLaunch = nil
        rig.host.stop(keepFiles: true)

        let restarted = try Rig(dir: rig.host.dir)
        let saved = try #require(restarted.host.server.state.projects.first)
        let requeued = try #require(saved.messages.first { $0.id == event.id })
        #expect(requeued.phase == .queued && requeued.coordinatorTurnOpen == nil)
        #expect(requeued.nativeDeliveryID != nil && requeued.nativeDeliveryID != oldDelivery)
        #expect(ProjectWakeups.operations(saved).contains(oldDelivery), "the cut-off delivery stays hidden from the conversation")
        #expect(saved.messages.filter { $0.source == event.source }.count == 1, "the same event, not a second one")
        await restarted.host.server.wakeProjectsInterruptedByRestart()
        try await eventually("the redelivered review finishes") {
            restarted.host.server.state.projects.first?.messages.first { $0.id == event.id }.map { $0.phase == .delivered && $0.coordinatorTurnOpen == nil } == true
        }
        let pi = try #require(restarted.agents.current[coordinator])
        #expect(pi.stdin("prompt").filter(isEvent).count == reviewsBefore + 1)
        restarted.host.server.onProjectRuntimeLaunch = nil
        restarted.host.stop(keepFiles: true)

        // Its review settled, so the next restart redelivers nothing.
        let again = try Rig(dir: rig.host.dir); defer { again.stop() }
        #expect(again.host.server.state.projects.first?.messages.first { $0.id == event.id }?.phase == .delivered)
        #expect(try await again.host.server.enqueue { again.host.server.projectRestartWakes.isEmpty })
    }

    /// `project_no_reply` ends only a turn a worker event woke: refused while the coordinator answers the person's message, and on an
    /// event's turn recorded on that event, which its durable history entry keeps.
    @Test func noReplyIsRefusedOnThePersonsTurnAndRecordedOnAWorkerEventsTurn() async throws {
        let rig = try Rig(); defer { rig.stop() }
        let project = try await rig.create(), space = try #require(project.linkedSpaces.first?.spaceID)
        let folder = rig.host.dir.appendingPathComponent("logical-projects/\(project.id.rawValue)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["events": [[["wait": "never", "timeout": 60]]]])
            .write(to: folder.appendingPathComponent("project-script.json"))
        let noReply = { (reason: String) in
            try await rig.host.server.projectTool(agentID: try #require(rig.host.server.state.projects.first?.coordinatorAgentID),
                                                  projectID: project.id, expectedRevision: 0, request: .noReply(reason: reason))
        }

        let person = UUID()
        _ = try #require(try await rig.perform(project.id, .message(operationID: person, text: "slow")).coordinatorAgentID)
        try await eventually("the coordinator answers the person") {
            rig.host.server.state.projects.first?.messages.first { $0.id == person }?.phase == .delivered
        }
        do { _ = try await noReply("Nothing to say"); Issue.record("A turn answering the person must reply") }
        catch let error as LogicalProjectsError { #expect(error.code == "no_reply_refused") }
        #expect(rig.host.server.state.projects.first?.messages.first { $0.id == person }?.noReply == nil)
        for pause in [1, 2] { FileManager.default.createFile(atPath: folder.appendingPathComponent("continue-\(pause)").path, contents: nil) }

        _ = try await rig.perform(project.id, .assign(operationID: UUID(), spaceID: space, title: "Quick", prompt: "hello"))
        try await eventually("the coordinator reviews the worker event") {
            rig.host.server.state.projects.first?.messages.contains { $0.source?.kind == .settled && $0.coordinatorTurnOpen == true } == true
        }
        let event = try #require(rig.host.server.state.projects.first?.messages.first { $0.source?.kind == .settled })
        _ = try await noReply("Settled as expected; nothing new for the person")
        #expect(rig.host.server.state.projects.first?.messages.first { $0.id == event.id }?.noReply == "Settled as expected; nothing new for the person")
        let task = try #require(event.source?.taskID)
        try await eventually("the event's history entry keeps the reason") {
            let page = try await rig.host.server.projectRuntime(project.id, expectedRevision: 0, request: .history(taskID: task)).historyPage ?? []
            return page.contains { $0.messageID == event.id && $0.noReply == "Settled as expected; nothing new for the person" }
        }
    }

    @Test func followupsReuseTheWorkerAndQuestionsCanBeAnsweredOnlyOnceAcrossViews() async throws {
        let rig = try Rig(); defer { rig.stop() }
        let project = try await rig.create(), space = try #require(project.linkedSpaces.first?.spaceID)
        _ = try await rig.perform(project.id, .assign(operationID: UUID(), spaceID: space, title: "Question", prompt: "ask"))
        try await eventually("worker launched") { rig.agents.current.count == 1 }
        let pi = try #require(rig.agents.current.values.first)
        let asked = try await pi.snapshot("worker question") { !$0.dialogs.isEmpty }
        try await eventually("question receipt persisted") { rig.host.server.state.projects.first?.tasks.first?.phase == .waiting }
        let state = try #require(rig.host.server.state.projects.first), task = try #require(state.tasks.first)
        #expect(task.phase == .waiting)
        for (revision, session, generation, dialog) in [
            (state.revision - 1, asked.piSessionID, asked.generation, "uuid-2"),
            (state.revision, "stale-session", asked.generation, "uuid-2"),
            (state.revision, asked.piSessionID, "stale-generation", "uuid-2"),
            (state.revision, asked.piSessionID, asked.generation, "missing-dialog")
        ] {
            let rejected = NativeThreadRequest.answer(expectedSessionID: session, generation: generation,
                operationID: UUID(), dialogID: dialog, answer: .confirm(value: true))
            do {
                let result = try await rig.host.server.answerProjectQuestion(project.id, expectedRevision: revision, taskID: task.id, request: rejected)
                #expect(result.failureCode != nil)
            } catch let error as LogicalProjectsError { #expect(error.code == "stale_project") }
            #expect(pi.stdin("extension_ui_response").isEmpty, "a rejected answer never reaches the worker")
        }
        let answer = NativeThreadRequest.answer(expectedSessionID: asked.piSessionID, generation: asked.generation,
                                               operationID: UUID(), dialogID: "uuid-2", answer: .confirm(value: true))
        #expect(try await rig.host.server.answerProjectQuestion(project.id, expectedRevision: state.revision, taskID: task.id, request: answer).failureCode == nil)
        let duplicate = NativeThreadRequest.answer(expectedSessionID: asked.piSessionID, generation: asked.generation,
                                                   operationID: UUID(), dialogID: "uuid-2", answer: .confirm(value: true))
        #expect(try await pi.request(duplicate).failureCode != nil)
        _ = try await pi.waitForStdin("extension_ui_response")
        #expect(pi.stdin("extension_ui_response").count == 1)
        try await eventually("question task settled") { rig.host.server.state.projects.first?.tasks.first?.phase == .settled }
        _ = try await rig.perform(project.id, .followUp(taskID: task.id, operationID: UUID(), text: "follow-up"))
        try await eventually("same worker received follow-up") { pi.stdin("prompt").count == 2 }
        #expect(rig.agents.current.count == 1)
        #expect(rig.host.server.state.projects.first?.tasks.first?.workerAgentID == pi.agent.id)
    }

    /// Projects never pause on their own: thirteen assignments (past the old twelve-activation bound) all run.
    @Test func manyAssignmentsAllRunAndTheProjectNeverPausesItself() async throws {
        let rig = try Rig(); defer { rig.stop() }
        let project = try await rig.create(), space = try #require(project.linkedSpaces.first?.spaceID)
        for i in 0..<13 { _ = try await rig.perform(project.id, .assign(operationID: UUID(), spaceID: space, title: "Task \(i)", prompt: "hello")) }
        try await eventually("all thirteen settled") { rig.host.server.state.projects.first?.tasks.filter { $0.phase == .settled }.count == 13 }
        #expect(rig.agents.current.count == 13)
        #expect(rig.host.server.state.projects.first?.paused == false)
    }

    /// A coordinator's parallel `project_assign` calls in one turn read one revision; each adds its own task, so none is refused
    /// as stale, and all four run together.
    @Test func parallelAssignmentsFromOneRevisionAllLand() async throws {
        let rig = try Rig(); defer { rig.stop() }
        let project = try await rig.create(), space = try #require(project.linkedSpaces.first?.spaceID)
        let revision = project.revision
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<4 {
                group.addTask { _ = try await rig.host.server.projectRuntime(project.id, expectedRevision: revision,
                    request: .assign(operationID: UUID(), spaceID: space, title: "Task \(i)", prompt: "slow")) }
            }
            try await group.waitForAll()
        }
        try await eventually("four run together") { rig.agents.current.count == 4 }
        #expect(rig.host.server.state.projects.first?.tasks.count == 4)
        for pi in rig.agents.current.values { pi.release(1); pi.release(2) }
    }

    /// The coordinator chooses a task's thinking level; a follow-up can change it, and the worker's pi is set to it before the prompt.
    @Test func aTasksThinkingLevelIsTheCoordinatorsChoice() async throws {
        let rig = try Rig(); defer { rig.stop() }
        let project = try await rig.create(), space = try #require(project.linkedSpaces.first?.spaceID)
        await #expect(throws: LogicalProjectsError.self) {
            try await rig.perform(project.id, .assign(operationID: UUID(), spaceID: space, title: "Bad", prompt: "hello", thinking: "extreme"))
        }
        await #expect(throws: LogicalProjectsError.self) {
            try await rig.perform(project.id, .assign(operationID: UUID(), spaceID: space, title: "Bad", prompt: "hello", model: "nobody/unlisted"))
        }
        _ = try await rig.perform(project.id, .assign(operationID: UUID(), spaceID: space, title: "Hard", prompt: "hello", thinking: "high"))
        try await eventually("settled") { rig.host.server.state.projects.first?.tasks.first?.phase == .settled }
        let task = try #require(rig.host.server.state.projects.first?.tasks.first)
        #expect(task.thinking == "high")
        let pi = try #require(rig.agents.current[task.workerAgentID])
        #expect(pi.stdin("set_thinking_level").last?["level"] as? String == "high")
        // Only the original unresolved assignment can iterate in this worker conversation.
        _ = try await rig.perform(project.id, .followUp(taskID: task.id, operationID: UUID(), text: "hello", thinking: "low"))
        try await eventually("follow-up settled") { pi.stdin("prompt").count == 2 && rig.host.server.state.projects.first?.tasks.first?.phase == .settled }
        #expect(rig.host.server.state.projects.first?.tasks.first?.thinking == "low")
        #expect(pi.stdin("set_thinking_level").last?["level"] as? String == "low")
        let resolved = try await rig.perform(project.id, .resolve(taskID: task.id))
        do {
            _ = try await rig.perform(project.id, .followUp(taskID: task.id, operationID: UUID(), text: "new work", model: "nobody/unlisted", thinking: "high"))
            Issue.record("A new follow-up must not reopen resolved work or change its model/thinking")
        } catch let error as LogicalProjectsError { #expect(error.code == "task_resolved") }
        #expect(rig.host.server.state.projects.first == resolved)
        #expect(pi.stdin("prompt").count == 2)
        #expect(pi.stdin("set_thinking_level").last?["level"] as? String == "low")
    }

    @Test func anExitedWorkerFailsItsAssignmentRatherThanHoldingTheQueueForever() async throws {
        let rig = try Rig(); defer { rig.stop() }
        let project = try await rig.create(), space = try #require(project.linkedSpaces.first?.spaceID)
        _ = try await rig.perform(project.id, .assign(operationID: UUID(), spaceID: space, title: "Exit", prompt: "die"))
        try await eventually("failed exited assignment") { rig.host.server.state.projects.first?.tasks.first?.phase == .failed }
        #expect(rig.host.server.state.projects.first?.tasks.first?.error?.contains("exited") == true)
        #expect(rig.agents.current.count == 1)
    }

    @Test func aFailedSettlementWriteStopsTheRun() async throws {
        let rig = try Rig(); defer { rig.stop() }
        let project = try await rig.create(), space = try #require(project.linkedSpaces.first?.spaceID)
        for i in 0..<3 { _ = try await rig.perform(project.id, .assign(operationID: UUID(), spaceID: space, title: "Task \(i)", prompt: "slow")) }
        try await eventually("three started workers") { rig.agents.current.count == 3 && rig.agents.current.values.allSatisfy { $0.stdin("prompt").count == 1 } }
        try FileManager.default.removeItem(at: rig.host.stateURL)
        try FileManager.default.createDirectory(at: rig.host.stateURL, withIntermediateDirectories: false)
        for pi in rig.agents.current.values { pi.release(1); pi.release(2) }
        try await eventually("failed persistence stops run admission") {
            await withCheckedContinuation { continuation in
                rig.host.server.queue.async { continuation.resume(returning: rig.host.server.projectRunStarts[project.id] == nil) }
            }
        }
        #expect(rig.agents.current.count == 3)
    }

    /// A host draining for an update starts no new Project worker: a worker can't park for the update, so it would hold the drain
    /// open. The assignment is kept, queued, for the next build.
    @Test func aDrainingHostStartsNoNewWorkers() async throws {
        let rig = try Rig(); defer { rig.stop() }
        let project = try await rig.create(), space = try #require(project.linkedSpaces.first?.spaceID)
        try await rig.host.server.enqueue { rig.host.server.beginParkingForUpdate() }
        for i in 0..<3 { _ = try await rig.perform(project.id, .assign(operationID: UUID(), spaceID: space, title: "Task \(i)", prompt: "hello")) }
        // Each assignment pumps the Project's queue; look once those pumps have finished.
        try await eventually("admission pumps finished") {
            (try? await rig.host.server.enqueue { rig.host.server.projectPumps.isEmpty && rig.host.server.projectPumpAgain.isEmpty }) == true
        }
        #expect(rig.host.server.state.projects.first?.tasks.map(\.phase) == Array(repeating: .queued, count: 3))
        #expect(rig.agents.current.isEmpty)
    }

    /// Work assigned under an older build's thread limit, or while the person has the Project paused, waits as `queued`. An upgrade is
    /// a restart, which resumes nothing, and the saved limit (here 1) no longer applies: the next run start admits every task at once.
    @Test func queuedWorkWaitsThroughPauseAndRestartThenStartsTogetherDespiteALegacyLimit() async throws {
        let rig = try Rig()
        let project = try await rig.create(), space = try #require(project.linkedSpaces.first?.spaceID)
        try await eventually("revision-fenced Pause") {
            guard let before = rig.host.server.state.projects.first else { return false }
            return (try? await rig.host.server.logicalProjects(.setPaused(projectID: project.id, expectedRevision: before.revision, paused: true))) != nil
        }
        for i in 0..<6 { _ = try await rig.perform(project.id, .assign(operationID: UUID(), spaceID: space, title: "Task \(i)", prompt: "slow")) }
        #expect(rig.host.server.state.projects.first?.tasks.map(\.phase) == Array(repeating: .queued, count: 6), "a paused Project holds its work")
        #expect(rig.agents.current.isEmpty)
        rig.host.server.onProjectRuntimeLaunch = nil
        rig.host.stop(keepFiles: true)

        // What an older build saved: the same record with a one-thread limit.
        let url = rig.host.stateURL
        var saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var projects = try #require(saved["projects"] as? [[String: Any]])
        var settings = try #require(projects[0]["settings"] as? [String: Any])
        settings["maxConcurrentWorkers"] = 1
        projects[0]["settings"] = settings; saved["projects"] = projects
        try JSONSerialization.data(withJSONObject: saved).write(to: url)

        let again = try Rig(dir: rig.host.dir); defer { again.stop() }
        let loaded = try #require(again.host.server.state.projects.first)
        #expect(loaded.paused && loaded.tasks.allSatisfy { $0.phase == .queued }, "the legacy record loads with its work still waiting")
        #expect(again.agents.current.isEmpty, "a restart starts nothing")
        try await eventually("revision-fenced Resume") {
            guard let before = again.host.server.state.projects.first else { return false }
            return (try? await again.host.server.logicalProjects(.setPaused(projectID: project.id, expectedRevision: before.revision, paused: false))) != nil
        }
        try await eventually("all six started") { again.agents.current.count == 6 && again.agents.current.values.allSatisfy { $0.stdin("prompt").count == 1 } }
        #expect(again.host.server.state.projects.first?.tasks.contains { $0.phase == .queued } == false)
        #expect(!(String(data: try Data(contentsOf: url), encoding: .utf8) ?? "").contains("maxConcurrentWorkers"), "the rewrite drops the old limit")
        for pi in again.agents.current.values { pi.release(1); pi.release(2) }
    }

    @Test func launchFailuresFreeSlotsWithoutRetryAndNeverPauseTheProject() async throws {
        let rig = try Rig(); defer { rig.stop() }
        rig.host.server.onProjectRuntimeLaunch = { _, done in done(.failure(WireError("launch refused"))) }
        let project = try await rig.create(), space = try #require(project.linkedSpaces.first?.spaceID)
        _ = try await rig.perform(project.id, .assign(operationID: UUID(), spaceID: space, title: "Fail", prompt: "hello"))
        try await eventually("failed reservation") { rig.host.server.state.projects.first?.tasks.first?.phase == .failed }
        #expect(rig.host.server.state.projects.first?.tasks.first?.error == "launch refused")
        #expect(rig.host.server.state.projects.first?.paused == false)
        #expect(await rig.host.server.listSessions().isEmpty)
    }
}
