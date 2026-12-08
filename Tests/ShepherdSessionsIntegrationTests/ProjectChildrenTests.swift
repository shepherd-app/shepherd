import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

@Suite("Project helpers and tool policy", .integrationTimeLimit)
struct ProjectChildrenTests {
    /// Admits helpers the way a worker's children extension does before each start: on its own children connection, for
    /// the current user turn. The host answers with the activation's scope.
    private func authorize(_ pi: PiAgent, on host: ScratchServer) async throws -> (ExtensionClient, ProjectChildScope) {
        let snapshot = try await pi.snapshot("native Project user turn") {
            let user = ($0.messages + $0.provisional).last { $0.role == "user" }
            return user?.operationID != nil && user?.status != "pending"
        }
        let client = try ExtensionClient(path: host.socketPath)
        try client.send(.helloChildren(agentID: pi.agent.id, projectScopes: true))
        try client.send(.childScope(id: 100, agentID: pi.agent.id, sessionID: snapshot.piSessionID,
                                   userTimestamp: (snapshot.messages + snapshot.provisional).last { $0.role == "user" }?.timestamp))
        let reply = try client.readReply()
        guard case .childScope(100, let scope?, _) = reply else { throw WireError("Project worker got no helper scope: \(reply)") }
        try await host.server.enqueue {
            #expect(host.server.currentProjectChildScope[pi.agent.id] == scope)
            #expect(host.server.projectChildAdmitted.contains(scope) && !host.server.projectChildDrained.contains(scope))
        }
        #expect(scope.workerAgentID == pi.agent.id && scope.generation == snapshot.generation)
        return (client, scope)
    }

    /// Outside an activation (after it settled, or in a person's own turn) a worker's helpers are its own, as in any thread.
    private func expectUnscopedHelpers(_ pi: PiAgent) async throws {
        let snapshot = try await pi.ready()
        let client = try ExtensionClient(path: pi.host.socketPath)
        defer { client.closeConnection() }
        try client.send(.helloChildren(agentID: pi.agent.id, projectScopes: true))
        try client.send(.childScope(id: 1, agentID: pi.agent.id, sessionID: snapshot.piSessionID,
                                   userTimestamp: (snapshot.messages + snapshot.provisional).last { $0.role == "user" }?.timestamp))
        guard case .childScope(1, nil, nil) = try client.readReply() else { throw WireError("Worker outside its activation got a Project scope") }
    }

    /// Peer threads, automations and Fleet would outlive the Project's pause and cancel: still refused for its workers.
    /// `controller`: the worker's registered children connection, when the test holds one (a second would take its commands).
    private func expectPeersRefused(_ pi: PiAgent, via controller: ExtensionClient? = nil) throws {
        let client = try controller ?? ExtensionClient(path: pi.host.socketPath)
        defer { if controller == nil { client.closeConnection() } }
        // A scope request on a connection that isn't the worker's children controller fails by ownership.
        let stranger = try ExtensionClient(path: pi.host.socketPath)
        defer { stranger.closeConnection() }
        try stranger.send(.childScope(id: 1, agentID: pi.agent.id, sessionID: "stale", userTimestamp: nil))
        guard case .error(1, "child_scope", _) = try stranger.readReply() else { throw WireError("Unregistered helper controller admitted") }
        if controller == nil { try client.send(.helloChildren(agentID: pi.agent.id, projectScopes: true)) }
        try client.send(.spawnAgent(id: 3, agentID: pi.agent.id, cwd: pi.host.dir.path, prompt: "bypass"))
        guard case .error(3, "project_scope", _) = try client.readReply() else { throw WireError("Project peer admitted") }
        try client.send(.createAutomation(id: 4, name: "Bypass", prompt: "loop", cwd: pi.host.dir.path, enabled: true, start: true))
        guard case .error(4, "project_scope", _) = try client.readReply() else { throw WireError("Project automation admitted without speaksFor") }
    }

    /// A worker's helpers are part of its turn: the task settles only once they finish, the person's row controls reach them,
    /// and once the activation ends the worker's helpers are its own again. The coordinator never gets helpers.
    @Test func localWorkerHelpersHoldItsTurnOpenAndTheCoordinatorGetsNone() async throws {
        let rig = try ProjectRuntimeTests.Rig(); defer { rig.stop() }
        let project = try await rig.create(), space = try #require(project.linkedSpaces.first?.spaceID)
        let coordinatorID = try #require(try await rig.perform(project.id, .message(operationID: UUID(), text: "hello")).coordinatorAgentID)
        try await eventually("coordinator prompted") { rig.agents.current[coordinatorID]?.stdin("prompt").count == 1 }
        let coordinator = try ExtensionClient(path: rig.host.socketPath)
        defer { coordinator.closeConnection() }
        try coordinator.send(.helloChildren(agentID: coordinatorID, projectScopes: true))
        try coordinator.send(.childScope(id: 1, agentID: coordinatorID, sessionID: "any", userTimestamp: nil))
        guard case .error(1, "project_scope", _) = try coordinator.readReply() else { throw WireError("Coordinator admitted helpers") }

        _ = try await rig.perform(project.id, .assign(operationID: UUID(), spaceID: space, title: "Worker", prompt: "tools:1"))
        try await eventually("worker consumed") { rig.agents.current.values.contains { $0.agent.id != coordinatorID && $0.stdin("prompt").count == 1 } }
        let pi = try #require(rig.agents.current.values.first { $0.agent.id != coordinatorID })
        let (controller, scope) = try await authorize(pi, on: rig.host)
        try expectPeersRefused(pi, via: controller)
        try controller.send(.setAgentChildren(agentID: pi.agent.id, children: [ChildRun(runID: "reviewer-1", label: "reviewer", state: "running")]))
        try await eventually("the helper is listed in the worker's thread") { try await pi.thread { $0.subagents.count } == 1 }
        let snapshot = try await pi.ready()
        let row = Task { try await pi.request(.subagentCommand(expectedSessionID: snapshot.piSessionID, generation: snapshot.generation,
                                                               operationID: UUID(), runID: "reviewer-1", action: .message, text: "focus on tests")) }
        guard case .childCommand(let rowID, "reviewer-1", .message, "focus on tests", _) = try controller.readReply() else { throw WireError("Row control did not reach the worker's helpers") }
        try controller.send(.childCommandResult(id: rowID, error: nil))
        _ = try await row.value

        pi.finishTool(1)
        guard case .projectChildren(let drainID, scope, .drain, _) = try controller.readReply() else { throw WireError("Expected helper drain") }
        #expect(rig.host.server.state.projects.first?.tasks.first?.phase == .running, "The turn waits for its helpers")
        try controller.send(.childCommandResult(id: drainID, error: nil))
        try await eventually("worker settled once its helpers finished") { rig.host.server.state.projects.first?.tasks.first?.phase == .settled }
        try await expectUnscopedHelpers(pi)
        _ = try await pi.send("tools:2 manual", from: pi.ready())
        _ = try await pi.snapshot("manual turn") { $0.running }
        try await expectUnscopedHelpers(pi)
        try expectPeersRefused(pi)
    }

    /// The smoke test's shape: the assignment names a skill (`$b-mode`, which the worker's input handler rewrites before pi keeps
    /// the message) and the worker starts a reviewer helper, as b-check does. Its turn ends first; once the last helper finishes,
    /// the task settles at once with the worker's final reply as its result, and the coordinator gets the settled event.
    @Test func aSkillAssignmentsHelpersReleaseItsTaskWithItsResultWhenTheLastOneFinishes() async throws {
        let rig = try ProjectRuntimeTests.Rig(); defer { rig.stop() }
        let project = try await rig.create(), space = try #require(project.linkedSpaces.first?.spaceID)
        let coordinatorID = try #require(try await rig.perform(project.id, .message(operationID: UUID(), text: "hello")).coordinatorAgentID)
        try await eventually("coordinator prompted") { rig.agents.current[coordinatorID]?.stdin("prompt").count == 1 }
        _ = try await rig.perform(project.id, .assign(operationID: UUID(), spaceID: space, title: "Smoke", prompt: "$b-mode review the diff tools:1"))
        try await eventually("worker consumed") { rig.agents.current.values.contains { $0.agent.id != coordinatorID && $0.stdin("prompt").count == 1 } }
        let pi = try #require(rig.agents.current.values.first { $0.agent.id != coordinatorID })
        // The rewritten message is the assignment's turn, so its helpers belong to the activation.
        let (controller, scope) = try await authorize(pi, on: rig.host)
        defer { controller.closeConnection() }
        let reviewer = ChildRun(runID: "bcheck-facts", label: "reviewer: review the diff", state: "running", startedAt: 1, role: "reviewer", projectScope: scope)
        try controller.send(.setAgentChildren(agentID: pi.agent.id, children: [reviewer]))

        pi.finishTool(1)
        guard case .projectChildren(let drainID, scope, .drain, _) = try controller.readReply() else { throw WireError("Expected helper drain") }
        _ = try await pi.snapshot("the worker's turn ended") { !$0.running }
        #expect(rig.host.server.state.projects.first?.tasks.first?.phase == .running, "The task waits for its helper")
        var done = reviewer
        done.state = "complete"; done.endedAt = 2
        try controller.send(.setAgentChildren(agentID: pi.agent.id, children: [done]))
        try controller.send(.childCommandResult(id: drainID, error: nil))

        try await eventually("the task settled once its last helper finished") { rig.host.server.state.projects.first?.tasks.first?.phase == .settled }
        let current = try #require(rig.host.server.state.projects.first), task = try #require(current.tasks.first)
        #expect(task.error == nil)
        var grant = try await rig.host.server.projectWorkerReadGrant(project.id); grant.caller = coordinatorID
        let read = try await rig.host.server.readProjectHistory(current, request: .result(taskID: task.id, operationID: task.operationID, offset: 0, sha256: nil), grant: grant)
        #expect(read.resultPage?.availability == .complete, "the worker's final reply is the task's result")
        try await eventually("the coordinator heard, with the final reply") {
            rig.agents.current[coordinatorID]?.stdin("prompt").contains {
                guard let text = $0["message"] as? String else { return false }
                return text.contains("Worker event") && text.contains(#"Reply to \/skill:b-mode review the diff"#)
            } == true
        }
    }

    /// A helper that stops answering can't hold its task forever, silently. The task stays visibly working with the helper's
    /// row in the worker's thread; the host keeps asking for its drain past each acknowledgement bound; and once the helper
    /// ends (here as its stall watchdog fails it, shepherd-children.ts `stalledChild`) the task settles and the coordinator hears.
    @Test func aStuckHelperEndsAndItsTaskSettlesAndWakesTheCoordinator() async throws {
        let rig = try ProjectRuntimeTests.Rig(); defer { rig.stop() }
        try await rig.host.server.enqueue { rig.host.server.projectChildDrainBound = 0.3 }
        let project = try await rig.create(), space = try #require(project.linkedSpaces.first?.spaceID)
        let coordinatorID = try #require(try await rig.perform(project.id, .message(operationID: UUID(), text: "hello")).coordinatorAgentID)
        try await eventually("coordinator prompted") { rig.agents.current[coordinatorID]?.stdin("prompt").count == 1 }
        _ = try await rig.perform(project.id, .assign(operationID: UUID(), spaceID: space, title: "Worker", prompt: "tools:1"))
        try await eventually("worker consumed") { rig.agents.current.values.contains { $0.agent.id != coordinatorID && $0.stdin("prompt").count == 1 } }
        let pi = try #require(rig.agents.current.values.first { $0.agent.id != coordinatorID })
        let (controller, scope) = try await authorize(pi, on: rig.host)
        defer { controller.closeConnection() }
        let reviewer = ChildRun(runID: "reviewer-1", label: "reviewer: review the diff", state: "running", startedAt: 1, role: "reviewer", projectScope: scope)
        try controller.send(.setAgentChildren(agentID: pi.agent.id, children: [reviewer]))
        try await eventually("the helper's row is in the worker's thread") { try await pi.thread { $0.subagents.map(\.runID) } == ["reviewer-1"] }

        pi.finishTool(1)
        guard case .projectChildren(_, scope, .drain, _) = try controller.readReply() else { throw WireError("Expected helper drain") }
        // Unanswered past the bound: asked again, and the task is still working.
        guard case .projectChildren(let again, scope, .drain, _) = try controller.readReply() else { throw WireError("Drain was not asked again") }
        #expect(rig.host.server.state.projects.first?.tasks.first?.phase == .running, "The turn waits for its helper")

        var failed = reviewer
        failed.state = "failed"; failed.endedAt = 2
        failed.exitReason = "exit 143 · No response from the model in 10 minutes, so Shepherd stopped waiting. Start it again to retry."
        try controller.send(.setAgentChildren(agentID: pi.agent.id, children: [failed]))
        try controller.send(.childCommandResult(id: again, error: nil))
        try await eventually("the task settled once its helper ended") { rig.host.server.state.projects.first?.tasks.first?.phase == .settled }
        try await eventually("the coordinator heard") {
            rig.agents.current[coordinatorID]?.stdin("prompt").contains { ($0["message"] as? String)?.contains("Worker event") == true } == true
        }
        #expect(try await pi.thread { $0.subagents.first?.exitReason }?.contains("No response from the model") == true)
    }

    @Test func executorWorkerHelpersShareItsDeadlineAndPeersStayRefused() async throws {
        let rig = try ProjectExecutionTests.Rig(); defer { rig.stop() }
        try await rig.host.server.enqueue { rig.host.server.executionDuration = 600 }
        let assignment = try await rig.assignment("tools:1")
        let owner = try await rig.remote.typed()
        _ = try await owner.projectExecution(.execute(assignment))
        let pi = try await rig.pi(assignment)
        owner.disconnect()
        #expect(rig.host.server.state.projects.isEmpty, "Executor authority comes from its retained assignment")
        let (controller, scope) = try await authorize(pi, on: rig.host)
        #expect(scope.key == assignment.key)
        let snapshot = try await pi.ready()
        try controller.send(.childScope(id: 101, agentID: pi.agent.id, sessionID: scope.sessionID,
                                       userTimestamp: (snapshot.messages + snapshot.provisional).last { $0.role == "user" }?.timestamp))
        guard case .childScope(101, scope, let deadline?) = try controller.readReply() else { throw WireError("Executor helpers got no deadline") }
        let receipt = try #require(rig.receipt(assignment))
        let duration = try #require(try await rig.host.server.enqueue { rig.host.server.executionDuration })
        #expect(deadline == (receipt.admittedAt + duration) * 1000, "Helpers stop at the assignment's own deadline")
        try expectPeersRefused(pi, via: controller)
        pi.finishTool(1)
        guard case .projectChildren(let drainID, scope, .drain, _) = try controller.readReply() else { throw WireError("Expected executor helper drain") }
        try controller.send(.childCommandResult(id: drainID, error: nil))
        try await eventually("executor settled after its helpers") { rig.receipt(assignment)?.phase == .settled }
        try await expectUnscopedHelpers(pi)
    }

    @Test func executorManualTurnKeepsMembershipWithoutOldPayloadOrActivationAuthority() async throws {
        let rig = try ProjectExecutionTests.Rig(); defer { rig.stop() }
        var assignment = try await rig.assignment("tools:1")
        assignment.instructions = "private original instructions"; assignment.memory = "private original memory"
        _ = try await rig.host.server.projectExecution(.execute(assignment))
        let pi = try await rig.pi(assignment)
        let assigned = try await pi.snapshot("assigned native turn consumed before steering") {
            $0.running && ($0.messages + $0.provisional).last { $0.role == "user" }?.operationID == assignment.key.operationID
        }
        try await eventually("assigned execution evidence persisted") { rig.receipt(assignment)?.phase == .sent }
        _ = try await pi.send("tools:2 manual takeover", delivery: .steer, from: assigned)
        pi.finishTool(1)
        _ = try await pi.snapshot("manual user turn consumed") {
            $0.running && ($0.messages + $0.provisional).last { $0.role == "user" }?.blocks.contains { $0.text.contains("manual takeover") } == true
        }
        try await eventually("manual takeover invalidates original execution") { rig.receipt(assignment)?.phase == .unknown }
        try await expectUnscopedHelpers(pi)
        try expectPeersRefused(pi)
        let context = try #require(rig.host.server.state.projectContext(for: pi.agent.id))
        #expect(context.tasks.first?.phase == .unknown && context.paused)
        #expect(context.settings.instructions.isEmpty && context.memory.isEmpty && context.tasks.first?.prompt.isEmpty == true)
        try await rig.host.server.enqueue { #expect(rig.host.server.currentProjectChildScope[pi.agent.id] == nil) }
        #expect(try await pi.ready().running, "Manual coding still runs without Project execution authority")
    }

    @Test func unrelatedThreadsKeepChildAdmissionAndPeerTools() async throws {
        let rig = try ProjectRuntimeTests.Rig(); defer { rig.stop() }
        _ = try await rig.create()
        let pi = try await PiAgent.launch(on: rig.host)
        let snapshot = try await pi.ready()
        let client = try ExtensionClient(path: rig.host.socketPath)
        defer { client.closeConnection() }
        try client.send(.helloChildren(agentID: pi.agent.id, projectScopes: true))
        try client.send(.childScope(id: 1, agentID: pi.agent.id, sessionID: snapshot.piSessionID,
                                   userTimestamp: (snapshot.messages + snapshot.provisional).last { $0.role == "user" }?.timestamp))
        guard case .childScope(1, nil, nil) = try client.readReply() else { throw WireError("Ordinary thread restricted") }
        rig.host.server.setAgentMessagePolicy(.always)
        let requests = Locked<[AgentPeerRequest]>([])
        rig.host.server.onAgentPeerRequest = { request, reply in requests.withValue { $0.append(request) }; reply(.ok) }
        try client.send(.spawnAgent(id: 2, agentID: pi.agent.id, cwd: rig.host.dir.path, prompt: "ordinary work"))
        #expect(try await client.reply() == .ok(id: 2))
        #expect(requests.current == [.spawn(agentID: pi.agent.id, cwd: rig.host.dir.path, prompt: "ordinary work")])
    }

    @Test func deletingALocalProjectReleasesServerMembershipWithoutAPermanentWorkerFlag() async throws {
        let rig = try ProjectRuntimeTests.Rig(); defer { rig.stop() }
        let project = try await rig.create(), space = try #require(project.linkedSpaces.first?.spaceID)
        _ = try await rig.perform(project.id, .assign(operationID: UUID(), spaceID: space, title: "Worker", prompt: "hello"))
        try await eventually("worker settled") { rig.host.server.state.projects.first?.tasks.first?.phase == .settled }
        let pi = try #require(rig.agents.current.values.first)
        try expectPeersRefused(pi)
        _ = try await rig.perform(project.id, .pause)
        try await eventually("Project interruption finished before deletion") {
            guard let current = rig.host.server.state.projects.first(where: { $0.id == project.id }) else { return false }
            return current.paused && !current.interruptPending
        }
        let paused = try #require(rig.host.server.state.projects.first { $0.id == project.id })
        _ = try await rig.host.server.logicalProjects(.delete(projectID: project.id, expectedRevision: paused.revision))
        #expect(rig.host.server.state.projectContext(for: pi.agent.id) == nil, "A fresh ordinary launch has no Project marker")
        let snapshot = try await pi.ready(), client = try ExtensionClient(path: rig.host.socketPath)
        defer { client.closeConnection() }
        try client.send(.helloChildren(agentID: pi.agent.id, projectScopes: true))
        try client.send(.childScope(id: 1, agentID: pi.agent.id, sessionID: snapshot.piSessionID,
                                   userTimestamp: (snapshot.messages + snapshot.provisional).last { $0.role == "user" }?.timestamp))
        guard case .childScope(1, nil, nil) = try client.readReply() else { throw WireError("Deleted Project left a permanent server restriction") }
    }

    @Test func localSettlementRetainsItsSlotAndPauseWaitsForTheMatchingControllerACK() async throws {
        let rig = try ProjectRuntimeTests.Rig(); defer { rig.stop() }
        let project = try await rig.create(), space = try #require(project.linkedSpaces.first?.spaceID)
        _ = try await rig.perform(project.id, .assign(operationID: UUID(), spaceID: space, title: "Worker", prompt: "tools:1"))
        try await eventually("worker consumed") { rig.agents.current.values.first?.stdin("prompt").count == 1 }
        let pi = try #require(rig.agents.current.values.first)
        let (controller, scope) = try await authorize(pi, on: rig.host)
        pi.finishTool(1)
        guard case .projectChildren(let drainID, scope, .drain, _) = try controller.readReply() else { throw WireError("Expected helper drain") }
        #expect(rig.host.server.state.projects.first?.tasks.first?.phase == .running)
        _ = try await rig.perform(project.id, .pause)
        guard case .projectChildren(let stopID, scope, .stop, _) = try controller.readReply() else { throw WireError("Expected scoped stop") }
        #expect(pi.stdin("abort").isEmpty)
        #expect(rig.host.server.state.projects.first?.interruptPending == true)
        // An ACK on another connection cannot discharge this controller's command.
        let stranger = try ExtensionClient(path: rig.host.socketPath)
        try stranger.send(.childCommandResult(id: stopID, error: nil))
        try stranger.send(.childScope(id: 101, agentID: pi.agent.id, sessionID: scope.sessionID, userTimestamp: nil))
        guard case .error(101, "child_scope", _) = try stranger.readReply() else { throw WireError("Unregistered controller accepted") }
        #expect(pi.stdin("abort").isEmpty)
        try controller.send(.childCommandResult(id: drainID, error: nil))
        // Drain is not the cancellation ACK: Stop still owns the admission/process-exit fence.
        #expect(rig.host.server.state.projects.first?.interruptPending == true)
        try controller.send(.childCommandResult(id: stopID, error: nil))
        try await eventually("native stop after helpers exited") { !pi.stdin("abort").isEmpty }
        // Every Stop of a thread also tells its children extension to stop the Bash it manages; a Pause is not the person's Stop, so it sweeps no helpers.
        #expect(try controller.readReply() == .stopManagedBash(sweepChildren: nil))
        try await eventually("Project settled after helper ACK") {
            rig.host.server.state.projects.first?.tasks.first?.phase == .settled && rig.host.server.state.projects.first?.interruptPending == false
        }
        _ = try await pi.send("tools:1 manual", from: pi.ready())
        let manual = try await pi.snapshot("manual native turn") {
            let user = ($0.messages + $0.provisional).last { $0.role == "user" }
            return $0.running && user?.status != "pending" && user?.blocks.contains { $0.text.contains("manual") } == true
        }
        try controller.send(.childScope(id: 102, agentID: pi.agent.id, sessionID: scope.sessionID,
                                       userTimestamp: (manual.messages + manual.provisional).last { $0.role == "user" }?.timestamp))
        guard case .childScope(102, nil, nil) = try controller.readReply() else { throw WireError("A person's own turn got the old activation's scope") }
    }

    @Test(arguments: [false, true])
    func customContinuationsKeepAuthorityButManualTakeoverAndScopedStopReleaseOnlyTheOldTask(drainBeforeTakeover: Bool) async throws {
        let rig = try ProjectRuntimeTests.Rig(); defer { rig.stop() }
        let project = try await rig.create(), space = try #require(project.linkedSpaces.first?.spaceID)
        _ = try await rig.perform(project.id, .assign(operationID: UUID(), spaceID: space, title: "Managed", prompt: "tools:1"))
        try await eventually("managed worker") { rig.agents.current.values.first?.stdin("prompt").count == 1 }
        let pi = try #require(rig.agents.current.values.first)
        let (controller, scope) = try await authorize(pi, on: rig.host)
        try await rig.host.server.enqueue {
            let thread = try #require(rig.host.server.rpcThread(forAgent: pi.agent.id))
            let notice = RPCMessage(role: "custom", content: [.text("untrusted helper result")], customType: "shepherd-child", display: false)
            thread.handle(.messageStart(message: notice)); thread.handle(.messageEnd(message: notice))
            #expect(rig.host.server.currentProjectChildScope[pi.agent.id] == scope)
            #expect(!rig.host.server.projectChildClosed.contains(scope))
        }
        var pendingDrain: Int?
        if drainBeforeTakeover {
            pi.finishTool(1)
            let reply = try controller.readReply()
            guard case .projectChildren(let id, scope, .drain, _) = reply else { throw WireError("Missing original-scope drain; received \(reply)") }
            pendingDrain = id
        }
        try await rig.host.server.enqueue {
            let thread = try #require(rig.host.server.rpcThread(forAgent: pi.agent.id))
            // Raw Pi input is still a real user message, but has no host operation ID.
            #expect(thread.session.send(.prompt(message: "tools:2 HUMAN_RESULT_MUST_NOT_BECOME_PROJECT_RESULT", streamingBehavior: .steer)))
        }
        if !drainBeforeTakeover { pi.finishTool(1) }
        try await eventually("native manual takeover recorded") { rig.host.server.state.projects.first?.tasks.first?.phase == .unknown }
        try await rig.host.server.enqueue {
            let thread = try #require(rig.host.server.rpcThread(forAgent: pi.agent.id))
            #expect(rig.host.server.currentProjectChildScope[pi.agent.id] == nil)
            #expect(rig.host.server.projectChildTakenOver.contains(scope))
            thread.handle(.messageStart(message: .init(role: "custom", content: [.text("late original child result")], customType: "shepherd-child", display: false)))
            #expect(rig.host.server.currentProjectChildScope[pi.agent.id] == nil, "Late notices never restore superseded authority")
        }
        _ = try await rig.perform(project.id, .pause)
        var stopReply = try controller.readReply()
        if case .projectChildren(let drain, scope, .drain, _) = stopReply {
            #expect(pendingDrain == nil, "At most one drain is in flight per exact scope")
            pendingDrain = drain
            stopReply = try controller.readReply()
        }
        guard case .projectChildren(let id, scope, .stop, _) = stopReply else { throw WireError("Missing original-scope stop; received \(stopReply)") }
        if let pendingDrain {
            try controller.send(.childCommandResult(id: pendingDrain, error: nil))
            try await eventually("earlier drain acknowledged without acknowledging Stop") {
                try await rig.host.server.enqueue { rig.host.server.projectChildDrained.contains(scope) }
            }
        }
        try await rig.host.server.enqueue {
            #expect(rig.host.server.currentProjectChildScope[pi.agent.id] == nil)
            #expect(rig.host.server.projectChildClosed.contains(scope))
            #expect(!rig.host.server.projectChildStopped.contains(scope), "A drain ACK cannot substitute for Stop")
        }
        #expect(rig.host.server.state.projects.first?.tasks.first?.phase == .unknown)
        #expect(rig.host.server.state.projects.first?.tasks.first?.phase.occupiesSlot == true)
        #expect(pi.stdin("abort").isEmpty)
        try controller.send(.childCommandResult(id: id, error: nil))
        try await eventually("old activation safely released") { rig.host.server.state.projects.first?.tasks.first?.phase == .settled }
        let stopped = try #require(rig.host.server.state.projects.first?.tasks.first)
        #expect(stopped.error?.contains("No manual result") == true)
        #expect(pi.stdin("abort").isEmpty)
        #expect(try await pi.ready().running)
        let resolved = try await rig.perform(project.id, .resolve(taskID: stopped.id))
        #expect(resolved.tasks.first?.phase == .resolved)
        #expect(!resolved.messages.contains { $0.text.contains("HUMAN_RESULT_MUST_NOT_BECOME_PROJECT_RESULT") })
    }

    @Test func localPauseRetainsTheNativeQuestionWhileStoppingItsHelpers() async throws {
        let rig = try ProjectRuntimeTests.Rig(); defer { rig.stop() }
        let project = try await rig.create(), space = try #require(project.linkedSpaces.first?.spaceID)
        _ = try await rig.perform(project.id, .assign(operationID: UUID(), spaceID: space, title: "Question", prompt: "ask"))
        try await eventually("local question") { rig.host.server.state.projects.first?.tasks.first?.phase == .waiting }
        let pi = try #require(rig.agents.current.values.first)
        let (controller, scope) = try await authorize(pi, on: rig.host)
        let original = try await pi.snapshot("original question") { !$0.dialogs.isEmpty }
        _ = try await rig.perform(project.id, .pause)
        guard case .projectChildren(let id, scope, .stop, _) = try controller.readReply() else { throw WireError("Missing local question helper stop") }
        #expect(rig.host.server.state.projects.first?.interruptPending == true)
        try controller.send(.childCommandResult(id: id, error: nil))
        try await eventually("local helpers acknowledged") { rig.host.server.state.projects.first?.interruptPending == false }
        let retained = try await pi.snapshot("same native question") { !$0.dialogs.isEmpty }
        #expect(retained.dialogs.first?.id == original.dialogs.first?.id)
        #expect(pi.stdin("abort").isEmpty)
        #expect(chmod(rig.host.dir.path, 0o500) == 0)
        defer { _ = chmod(rig.host.dir.path, 0o700) }
        await #expect(throws: (any Error).self) { try await rig.perform(project.id, .resume) }
        try await rig.host.server.enqueue {
            #expect(rig.host.server.currentProjectChildScope[pi.agent.id] == scope)
            #expect(rig.host.server.projectChildClosed.contains(scope))
        }
        #expect(rig.host.server.state.projects.first?.tasks.first?.childScopeEpoch == nil)
        #expect(chmod(rig.host.dir.path, 0o700) == 0)
        _ = try await rig.perform(project.id, .resume)
        let (freshController, fresh) = try await authorize(pi, on: rig.host)
        #expect(fresh.epoch == scope.epoch + 1 && fresh.key == scope.key)
        #expect(rig.host.server.state.projects.first?.tasks.first?.childScopeEpoch == fresh.epoch)
        _ = try await rig.perform(project.id, .resume)
        try await rig.host.server.enqueue {
            #expect(rig.host.server.currentProjectChildScope[pi.agent.id] == fresh)
            #expect(!rig.host.server.projectChildClosed.contains(fresh), "Publisher may use only the new scope")
            #expect(rig.host.server.projectChildClosed.contains(scope), "Stale publishers remain fenced")
        }
        _ = try await rig.host.server.nativeThread(agentID: pi.agent.id,
            request: .answer(expectedSessionID: scope.sessionID, generation: scope.generation, operationID: UUID(),
                             dialogID: try #require(retained.dialogs.first?.id), answer: .confirm(value: true)))
        guard case .projectChildren(let drain, fresh, .drain, _) = try freshController.readReply() else { throw WireError("Resumed local work did not drain its fresh helpers") }
        #expect(rig.host.server.state.projects.first?.tasks.first?.phase.occupiesSlot == true)
        try freshController.send(.childCommandResult(id: drain, error: nil))
        try await eventually("resumed question and helpers settle") { rig.host.server.state.projects.first?.tasks.first?.phase == .settled }
    }

    @Test func executorPauseKeepsTheQuestionButDisconnectNeverClaimsHelpersStopped() async throws {
        let rig = try ProjectExecutionTests.Rig(); defer { rig.stop() }
        let assignment = try await rig.assignment("ask")
        let owner = try await rig.remote.typed()
        _ = try await owner.projectExecution(.execute(assignment))
        let pi = try await rig.pi(assignment)
        try await eventually("executor question") { rig.receipt(assignment)?.phase == .waiting }
        owner.disconnect()
        let (controller, scope) = try await authorize(pi, on: rig.host) // Already assigned work needs no live owner.
        #expect(scope.key == assignment.key)
        let reconnected = try await rig.remote.typed(); defer { reconnected.disconnect() }
        let paused = Task { try await reconnected.projectExecution(.pause(key: assignment.key)) }
        guard case .projectChildren(_, scope, .stop, _) = try controller.readReply() else { throw WireError("Missing question helper stop") }
        #expect(rig.receipt(assignment)?.helpersStopped == false)
        controller.closeConnection()
        await #expect(throws: RemoteHostClientError.self) { try await paused.value }
        #expect(rig.receipt(assignment)?.phase == .waiting)
        #expect(rig.receipt(assignment)?.helpersStopped == false)
        #expect(pi.stdin("abort").isEmpty)
        await #expect(throws: RemoteHostClientError.self) { try await reconnected.projectExecution(.resume(key: assignment.key)) }
        let retry = try ExtensionClient(path: rig.host.socketPath)
        try retry.send(.helloChildren(agentID: pi.agent.id, projectScopes: true))
        let question = try await pi.snapshot("question survives helper disconnection") { !$0.dialogs.isEmpty }
        try retry.send(.childScope(id: 103, agentID: pi.agent.id, sessionID: scope.sessionID,
                                  userTimestamp: (question.messages + question.provisional).last { $0.role == "user" }?.timestamp))
        guard case .error(103, "project_scope", _) = try retry.readReply() else { throw WireError("Project policy lost on reconnect") }
        let again = Task { try await reconnected.projectExecution(.pause(key: assignment.key)) }
        guard case .projectChildren(let id, scope, .stop, _) = try retry.readReply() else { throw WireError("Missing retried scope stop") }
        try retry.send(.childCommandResult(id: id, error: nil))
        let result = try await again.value
        #expect(result.receipt.helpersStopped == true && result.receipt.phase == .waiting)
        #expect(pi.stdin("abort").isEmpty)
        try await rig.host.server.enqueue {
            #expect(rig.host.server.canResumeProjectChildScope(scope))
            var wrong = scope; wrong.generation = "not-the-native-generation"
            rig.host.server.currentProjectChildScope[pi.agent.id] = wrong
            rig.host.server.projectChildClosed.insert(wrong)
            rig.host.server.projectChildStopped.insert(wrong)
            rig.host.server.projectChildDrained.insert(wrong)
            #expect(!rig.host.server.canResumeProjectChildScope(wrong), "Even matching saved ACKs cannot authorize the wrong native generation")
            rig.host.server.currentProjectChildScope[pi.agent.id] = scope
            wrong = scope; wrong.workerAgentID = .init()
            #expect(!rig.host.server.canResumeProjectChildScope(wrong))
        }
        #expect(chmod(rig.host.dir.path, 0o500) == 0)
        defer { _ = chmod(rig.host.dir.path, 0o700) }
        await #expect(throws: RemoteHostClientError.self) { try await reconnected.projectExecution(.resume(key: assignment.key)) }
        #expect(rig.receipt(assignment)?.ownerPaused == true && rig.receipt(assignment)?.childScopeEpoch == nil)
        try await rig.host.server.enqueue { #expect(rig.host.server.projectChildClosed.contains(scope)) }
        #expect(chmod(rig.host.dir.path, 0o700) == 0)
        let resumed = try await reconnected.projectExecution(.resume(key: assignment.key))
        let duplicate = try await reconnected.projectExecution(.resume(key: assignment.key))
        #expect(duplicate.receipt == resumed.receipt, "Duplicate Resume neither rotates nor restarts its deadline")
        let (freshController, fresh) = try await authorize(pi, on: rig.host)
        #expect(fresh.epoch == scope.epoch + 1 && fresh.key == scope.key)
        #expect(resumed.receipt.childScopeEpoch == fresh.epoch)
        try await rig.host.server.enqueue {
            #expect(rig.host.server.currentProjectChildScope[pi.agent.id] == fresh)
            #expect(!rig.host.server.projectChildClosed.contains(fresh))
            #expect(rig.host.server.projectChildClosed.contains(scope))
            #expect(rig.host.server.projectChildScope(resumed.receipt) == fresh)
        }
        _ = try await reconnected.projectExecution(.answer(key: assignment.key,
            request: .answer(expectedSessionID: scope.sessionID, generation: scope.generation, operationID: UUID(),
                             dialogID: try #require(question.dialogs.first?.id), answer: .confirm(value: true))))
        guard case .projectChildren(let drain, fresh, .drain, _) = try freshController.readReply() else { throw WireError("Resumed executor did not drain its fresh helpers") }
        #expect(rig.receipt(assignment)?.phase.active == true)
        try freshController.send(.childCommandResult(id: drain, error: nil))
        try await eventually("resumed executor question and helpers settle") { rig.receipt(assignment)?.phase == .settled }
    }

    @Test(arguments: [false, true])
    func resumeNeverRestoresAuthorityAfterNativeManualConsumptionOfAParkedQuestion(duringSave: Bool) async throws {
        let rig = try ProjectExecutionTests.Rig(); defer { rig.stop() }
        let assignment = try await rig.assignment("ask")
        _ = try await rig.host.server.projectExecution(.execute(assignment))
        let pi = try await rig.pi(assignment)
        try await eventually("parked question") { rig.receipt(assignment)?.phase == .waiting }
        let (controller, scope) = try await authorize(pi, on: rig.host)
        let pause = Task { try await rig.host.server.projectExecution(.pause(key: assignment.key)) }
        guard case .projectChildren(let id, scope, .stop, _) = try controller.readReply() else { throw WireError("Missing scoped Stop") }
        try controller.send(.childCommandResult(id: id, error: nil))
        _ = try await pause.value
        let gate = DispatchSemaphore(value: 0), entered = Locked(false)
        defer { gate.signal() }
        var resume: Task<ProjectExecutionResult, Error>?
        if duringSave {
            rig.host.server.logicalProjectFiles.async { entered.withValue { $0 = true }; gate.wait() }
            try await eventually("Resume disk gate installed") { entered.current }
            resume = Task { try await rig.host.server.projectExecution(.resume(key: assignment.key)) }
            try await eventually("Resume staged before manual consumption") {
                try await rig.host.server.enqueue { !rig.host.server.executionSaves.isEmpty }
            }
        }
        try await rig.host.server.enqueue {
            let thread = try #require(rig.host.server.rpcThread(forAgent: pi.agent.id))
            // The trusted native event, not helper prose or a caller-supplied operation, is the fence.
            thread.handle(.messageStart(message: .init(role: "user", content: [.text("manual takeover")], timestamp: Date().timeIntervalSince1970 * 1000)))
            #expect(rig.host.server.currentProjectChildScope[pi.agent.id] == nil)
            #expect(!rig.host.server.canResumeProjectChildScope(scope))
        }
        gate.signal()
        if let resume { _ = try await resume.value }
        else {
            await #expect(throws: LogicalProjectsError.self) { try await rig.host.server.projectExecution(.resume(key: assignment.key)) }
            #expect(rig.receipt(assignment)?.childScopeEpoch == nil)
        }
        try await eventually("takeover persisted") { rig.receipt(assignment)?.phase == .unknown }
        #expect(pi.stdin("abort").isEmpty)
        try await rig.host.server.enqueue {
            let thread = try #require(rig.host.server.rpcThread(forAgent: pi.agent.id))
            thread.handle(.messageStart(message: .init(role: "custom", content: [.text("late old result")], customType: "shepherd-child", display: false)))
            #expect(rig.host.server.currentProjectChildScope[pi.agent.id] == nil)
            #expect(rig.host.server.projectChildClosed.contains(scope))
        }
    }

    @Test func executorRootSettlementWaitsForHelpersAndFollowUpGetsANewScope() async throws {
        let rig = try ProjectExecutionTests.Rig(); defer { rig.stop() }
        let assignment = try await rig.assignment("tools:1")
        _ = try await rig.host.server.projectExecution(.execute(assignment))
        let pi = try await rig.pi(assignment)
        let (controller, scope) = try await authorize(pi, on: rig.host)
        try await eventually("consumed activation receipt persisted") { rig.receipt(assignment)?.phase == .sent }
        pi.finishTool(1)
        guard case .projectChildren(let id, scope, .drain, _) = try controller.readReply() else { throw WireError("Missing executor drain") }
        #expect(rig.receipt(assignment)?.phase == .sent)
        try controller.send(.childCommandResult(id: id, error: nil))
        try await eventually("executor helpers settled") { rig.receipt(assignment)?.phase == .settled }
        try await rig.host.server.enqueue {
            #expect(rig.host.server.currentProjectChildScope[pi.agent.id] == nil)
            #expect(rig.host.server.projectChildClosed.contains(scope))
        }
        var followUp = assignment
        followUp.key.operationID = UUID(); followUp.prompt = "tools:2 new activation"
        _ = try await rig.host.server.projectExecution(.execute(followUp))
        try await eventually("new operation consumed") { rig.receipt(followUp)?.phase == .sent }
        let (next, nextScope) = try await authorize(pi, on: rig.host)
        #expect(nextScope.key == followUp.key && nextScope != scope)
        _ = try await rig.host.server.projectExecution(.cancel(key: assignment.key))
        let snapshot = try await pi.snapshot("follow-up still running") { $0.running }
        try next.send(.childScope(id: 107, agentID: pi.agent.id, sessionID: nextScope.sessionID,
                                 userTimestamp: (snapshot.messages + snapshot.provisional).last { $0.role == "user" }?.timestamp))
        guard case .childScope(107, nextScope, _) = try next.readReply() else { throw WireError("Cancelling the old operation closed the follow-up's helpers") }
        try await rig.host.server.enqueue { #expect(rig.host.server.currentProjectChildScope[pi.agent.id] == nextScope) }
        #expect(pi.stdin("abort").isEmpty)
    }

    @Test func executorManualTakeoverReleasesTheOldReservationOnlyAfterScopedHelperStop() async throws {
        let rig = try ProjectExecutionTests.Rig(); defer { rig.stop() }
        let assignment = try await rig.assignment("tools:1")
        _ = try await rig.host.server.projectExecution(.execute(assignment))
        let pi = try await rig.pi(assignment)
        let (controller, scope) = try await authorize(pi, on: rig.host)
        _ = try await pi.send("tools:2 manual", delivery: .steer, from: pi.ready())
        pi.finishTool(1)
        try await eventually("executor native takeover") { rig.receipt(assignment)?.phase == .unknown }
        _ = try await rig.host.server.projectExecution(.cancel(key: assignment.key))
        guard case .projectChildren(let id, scope, .stop, _) = try controller.readReply() else { throw WireError("Missing superseded helper stop") }
        #expect(rig.receipt(assignment)?.phase == .interruptPending)
        try controller.send(.childCommandResult(id: id, error: nil))
        try await eventually("old executor slot released with exit evidence") { rig.receipt(assignment)?.phase == .cancelled }
        #expect(rig.receipt(assignment)?.resultText == nil)
        #expect(pi.stdin("abort").isEmpty)
        #expect(try await pi.ready().running)
    }

    @Test func nativeStopDuringProjectWorkClosesHelpersBeforeAcknowledgingTheParentAbort() async throws {
        let rig = try ProjectExecutionTests.Rig(); defer { rig.stop() }
        let assignment = try await rig.assignment("tools:1")
        _ = try await rig.host.server.projectExecution(.execute(assignment))
        let pi = try await rig.pi(assignment)
        let (controller, scope) = try await authorize(pi, on: rig.host)
        let stopping = Task { try await pi.request(.abort(expectedSessionID: scope.sessionID, generation: scope.generation, operationID: UUID())) }
        #expect(try controller.readReply() == .stopManagedBash(sweepChildren: true))
        let reply = try controller.readReply()
        guard case .projectChildren(let id, scope, .stop, .some(true)) = reply else { throw WireError("Native Stop did not authorize sweeping the helpers it stops: \(reply)") }
        #expect(pi.stdin("abort").isEmpty)
        try controller.send(.childCommandResult(id: id, error: nil))
        guard case .accepted = try await stopping.value else { throw WireError("Native Stop not acknowledged") }
        #expect(pi.stdin("abort").count == 1)
        try await eventually("native stopped task settles") { rig.receipt(assignment)?.phase == .settled }
    }

    @Test func disconnectedHelperControllerCannotDefeatTheExecutorDeadlineOrReleaseItsReservation() async throws {
        let rig = try ProjectExecutionTests.Rig(); defer { rig.stop() }
        try await rig.host.server.enqueue { rig.host.server.executionDuration = 2 }
        let assignment = try await rig.assignment("tools:1 deadline disconnected")
        _ = try await rig.host.server.projectExecution(.execute(assignment))
        let pi = try await rig.pi(assignment)
        let (controller, scope) = try await authorize(pi, on: rig.host)
        controller.closeConnection()
        try await eventually("deadline aborts root despite missing helper controller") { pi.stdin("abort").count == 1 }
        _ = try await pi.snapshot("root is stopped") { !$0.running }
        #expect(rig.receipt(assignment)?.phase == .interruptPending)
        #expect(rig.receipt(assignment)?.helpersStopped != true)
        try await rig.host.server.enqueue {
            #expect(rig.host.server.projectChildClosed.contains(scope))
            #expect(!rig.host.server.projectChildStopped.contains(scope))
            #expect(!rig.host.server.projectChildDrained.contains(scope))
        }
        _ = try await pi.send("tools:2 manual after failed cleanup", from: pi.ready())
        try await eventually("manual takeover") { rig.receipt(assignment)?.phase == .unknown }
        _ = try await rig.host.server.projectExecution(.cancel(key: assignment.key))
        try await eventually("failed helper retry finished") {
            try await rig.host.server.enqueue { !rig.host.server.executionInterrupts.contains(assignment.key) }
        }
        #expect(pi.stdin("abort").count == 1, "A retry must not abort the later manual turn")
        #expect(try await pi.ready().running)
        #expect(rig.receipt(assignment)?.phase != .cancelled)
    }

    @Test(arguments: [false, true])
    func localPauseTimeoutStopsOnlyItsOriginalRootAndNeverAcknowledgesHelperCleanup(manualTakeover: Bool) async throws {
        let rig = try ProjectRuntimeTests.Rig(); defer { rig.stop() }
        let project = try await rig.create(), space = try #require(project.linkedSpaces.first?.spaceID)
        _ = try await rig.perform(project.id, .assign(operationID: UUID(), spaceID: space, title: "Unacknowledged helpers", prompt: "tools:1"))
        try await eventually("managed worker") { rig.agents.current.values.first?.stdin("prompt").count == 1 }
        let pi = try #require(rig.agents.current.values.first)
        let (controller, scope) = try await authorize(pi, on: rig.host)
        try await rig.host.server.enqueue { rig.host.server.projectChildStopBound = 1.5 }
        _ = try await rig.perform(project.id, .pause)
        guard case .projectChildren(_, scope, .stop, _) = try controller.readReply() else { throw WireError("Missing scoped Stop") }
        if manualTakeover {
            _ = try await pi.send("tools:2 manual during helper timeout", delivery: .steer, from: pi.ready())
            pi.finishTool(1)
            try await eventually("manual message supersedes managed turn") { rig.host.server.state.projects.first?.tasks.first?.phase == .unknown }
        }
        // The acknowledgement timeout runs for real, shortened; no successful reply is fabricated.
        try await eventually("unacknowledged helper Stop times out") {
            try await rig.host.server.enqueue { !rig.host.server.projectInterrupts.contains(pi.agent.id) }
        }
        if manualTakeover {
            #expect(pi.stdin("abort").isEmpty)
            #expect(try await pi.ready().running)
        } else {
            #expect(pi.stdin("abort").count == 1)
            _ = try await pi.snapshot("managed root stopped despite helper timeout") { !$0.running }
        }
        #expect(rig.host.server.state.projects.first?.interruptPending == true)
        #expect(rig.host.server.state.projects.first?.tasks.first?.phase.occupiesSlot == true)
        try await rig.host.server.enqueue {
            #expect(rig.host.server.projectChildClosed.contains(scope))
            #expect(!rig.host.server.projectChildStopped.contains(scope))
            #expect(!rig.host.server.projectInterruptAcknowledged.contains(pi.agent.id))
        }
    }

    @Test func executionDeadlineUsesTheSameScopedStopAndWaitsForHelperExitEvidence() async throws {
        let rig = try ProjectExecutionTests.Rig(); defer { rig.stop() }
        try await rig.host.server.enqueue { rig.host.server.executionDuration = 2 }
        let assignment = try await rig.assignment("tools:1 deadline")
        _ = try await rig.host.server.projectExecution(.execute(assignment))
        let pi = try await rig.pi(assignment)
        let (controller, scope) = try await authorize(pi, on: rig.host)
        guard case .projectChildren(let id, scope, .stop, nil) = try controller.readReply() else { throw WireError("Deadline did not stop helpers without sweeping") }
        #expect(rig.receipt(assignment)?.phase == .interruptPending)
        #expect(pi.stdin("abort").isEmpty)
        try controller.send(.childCommandResult(id: id, error: nil))
        try await eventually("bounded activation cancelled after helper ACK") { rig.receipt(assignment)?.phase == .cancelled }
        #expect(pi.stdin("abort").count == 1)
    }

    @Test func oldControllerCannotClaimScopedCancellationAndScopeLookupCannotChangeAgentOrSession() async throws {
        let rig = try ProjectExecutionTests.Rig(); defer { rig.stop() }
        let assignment = try await rig.assignment("tools:1")
        _ = try await rig.host.server.projectExecution(.execute(assignment))
        let pi = try await rig.pi(assignment)
        try await eventually("executor sent") { rig.receipt(assignment)?.phase == .sent }
        let (controller, scope) = try await authorize(pi, on: rig.host)
        try controller.send(.childScope(id: 104, agentID: AgentID(), sessionID: scope.sessionID, userTimestamp: nil))
        guard case .error(104, _, _) = try controller.readReply() else { throw WireError("Other agent accepted") }
        try controller.send(.childScope(id: 105, agentID: pi.agent.id, sessionID: "wrong", userTimestamp: nil))
        guard case .error(105, _, _) = try controller.readReply() else { throw WireError("Other session accepted") }
        controller.closeConnection()
        let old = try ExtensionClient(path: rig.host.socketPath)
        try old.send(.helloChildren(agentID: pi.agent.id))
        try old.send(.childScope(id: 106, agentID: pi.agent.id, sessionID: scope.sessionID, userTimestamp: nil))
        _ = try old.readReply() // Orders registration before cancellation.
        _ = try await rig.host.server.projectExecution(.cancel(key: assignment.key))
        try await eventually("cancellation remains pending") { rig.receipt(assignment)?.phase == .interruptPending }
        #expect(pi.stdin("abort").isEmpty)
    }
}
