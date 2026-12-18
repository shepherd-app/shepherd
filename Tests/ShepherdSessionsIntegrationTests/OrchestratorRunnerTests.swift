import Darwin
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdTestSupport
import Testing
@testable import ShepherdSessions

/// `OrchestratorRunner` against the scripted stub pi, launched the way the app does: one fresh pi
/// per turn, the final answer captured, a person's decision refused, a stop that reaches only its
/// own agent, and no process left behind.
@Suite("Orchestrator runner", .integrationTimeLimit)
struct OrchestratorRunnerTests {
    final class Fixture: @unchecked Sendable {
        let root: URL
        let queue = DispatchQueue(label: "test.orchestrator")
        let runner: OrchestratorRunner
        let extensionPath: String

        init() throws {
            try StubPi.installAsEngine()
            root = try makeScratchDirectory("orchestrator")
            let pi = PiSetup(engine: PiSetup.app.engine, home: root.appendingPathComponent("support/pi"), userHome: root.path)
            try #require(pi.prepare() == nil)
            extensionPath = root.appendingPathComponent("orchestrator.ts").path
            try Data("// stand-in\n".utf8).write(to: URL(fileURLWithPath: extensionPath))
            let path = extensionPath
            runner = OrchestratorRunner(queue: queue, setup: pi, socket: root.appendingPathComponent("s.sock").path, extensionPath: { path })
        }

        func cwd(_ name: String) throws -> String {
            let url = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url.path
        }

        /// One turn's result, once the runner reports it.
        func turn(_ agent: AgentID, cwd: String, lead: Bool = true, readOnly: Bool = false, prompt: String, marker: UUID = UUID(), receipt: URL? = nil) async -> Result<String, Error> {
            await withCheckedContinuation { continuation in
                queue.async {
                    do {
                        try self.runner.start(agent: agent, session: "session-\(agent.rawValue)", cwd: cwd, model: nil, lead: lead, readOnly: readOnly, prompt: prompt, processMarker: marker, exitReceipt: receipt) {
                            continuation.resume(returning: $0)
                        }
                    } catch {
                        continuation.resume(returning: .failure(error))
                    }
                }
            }
        }

        func pid(_ agent: AgentID) -> pid_t? { queue.sync { runner.processIdentifier(of: agent) } }
        func owns(_ agent: AgentID, _ pid: pid_t) -> Bool { queue.sync { runner.owns(agent, pid: pid) } }
        func stop(_ agent: AgentID) { queue.async { self.runner.stop(agent) } }

        func launch(of agent: AgentID) throws -> StubPi.Launch {
            try #require(StubPi.launches().last { $0.env["SHEPHERD_AGENT_ID"] == agent.rawValue })
        }

        func isGone(_ pid: pid_t) -> Bool { kill(pid, 0) != 0 && errno == ESRCH }

        deinit { try? FileManager.default.removeItem(at: root) }
    }

    @Test func aLeadTurnReportsItsFinalAnswerAndLeavesNoProcess() async throws {
        let fixture = try Fixture(), agent = AgentID()
        let cwd = try fixture.cwd("lead")
        let result = await fixture.turn(agent, cwd: cwd, prompt: "hello")
        #expect(try result.get() == "Hello line\u{2028}sep world")
        #expect(fixture.pid(agent) == nil, "the turn is over and the agent may start another")

        let launch = try fixture.launch(of: agent)
        #expect(launch.env["SHEPHERD_ORCHESTRATOR_ROLE"] == "lead")
        #expect(launch.env["SHEPHERD_SOCKET"] == fixture.root.appendingPathComponent("s.sock").path)
        #expect(launch.argv.contains("--no-builtin-tools"))
        #expect(launch.argv.contains("--no-extensions"))
        #expect(launch.argv.contains("--no-mcp"))
        #expect(launch.argv.contains("session-\(agent.rawValue)"))
        let loaded = launch.argv.enumerated().filter { $0.element == "-e" }.map { launch.argv[$0.offset + 1] }
        #expect(loaded == [fixture.extensionPath], "no extension but the Orchestrator's")
    }

    @Test func eachTurnIsAFreshPiResumingTheSameSession() async throws {
        let fixture = try Fixture(), agent = AgentID()
        let cwd = try fixture.cwd("again")
        _ = try await fixture.turn(agent, cwd: cwd, prompt: "hello").get()
        _ = try await fixture.turn(agent, cwd: cwd, prompt: "hello").get()
        let launches = StubPi.launches().filter { $0.env["SHEPHERD_AGENT_ID"] == agent.rawValue }
        #expect(launches.count == 2)
        let ids = launches.map { $0.argv.drop { $0 != "--session-id" }.dropFirst().first }
        #expect(ids == ["session-\(agent.rawValue)", "session-\(agent.rawValue)"])
    }

    @Test(arguments: [false, true])
    func stopReapsTheEngineerAndItsDetachedJobBeforeCompletion(shuttingDown: Bool) async throws {
        let fixture = try Fixture(), agent = AgentID()
        let cwd = try fixture.cwd("background")
        let dir = URL(fileURLWithPath: cwd)
        try Data().write(to: dir.appendingPathComponent("ignore-abort"))
        let file = dir.appendingPathComponent("fleet-child-pid")
        let task = Task { await fixture.turn(agent, cwd: cwd, lead: false, prompt: "flaky-hold fleet-close-background fleet-detached") }
        defer { fixture.stop(agent) }
        func child() -> pid_t? { (try? String(contentsOf: file, encoding: .utf8)).flatMap(Int32.init) }
        try await eventually("the detached job to report its pid") { child() != nil }
        let pi = try #require(fixture.pid(agent))
        let job = try #require(child())
        #expect(kill(job, 0) == 0)
        if shuttingDown {
            fixture.queue.sync { fixture.runner.shutdown(reapDeadline: .now() + .seconds(2)) }
        } else {
            fixture.stop(agent)
        }
        let result = await task.value
        guard case .failure(let error) = result, case .stopped? = error as? OrchestratorTurnFailure else {
            Issue.record("Stop was not confirmed: \(result)"); return
        }
        #expect(fixture.isGone(pi))
        #expect(fixture.isGone(job))
    }

    @Test func theWriteBoundaryIncludesHardLinksEvenInHiddenFolders() throws {
        let root = try makeScratchDirectory("space-links")
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = FileManager.default
        let space = root.appendingPathComponent("Atlas")
        let hidden = space.appendingPathComponent(".data")
        try manager.createDirectory(at: hidden, withIntermediateDirectories: true)
        let file = space.appendingPathComponent("revenue")
        try Data("before".utf8).write(to: file)
        try manager.linkItem(at: file, to: hidden.appendingPathComponent("internal"))
        try OrchestratorWriteScope.checkLinks(in: space.path)
        try manager.linkItem(at: file, to: root.appendingPathComponent("outside"))
        #expect(throws: OrchestrationError.self) { try OrchestratorWriteScope.checkLinks(in: space.path) }
    }

    @Test func aSharedFileInAPrivateSessionPreventsFollowUpLaunch() async throws {
        let f = try Fixture(), agent = AgentID()
        let cwd = try f.cwd("work")
        let folder = try f.cwd("support/pi/orchestrator-sessions/session-\(agent.rawValue)")
        let alias = URL(fileURLWithPath: folder).appendingPathComponent("reopened.jsonl")
        try FileManager.default.linkItem(at: URL(fileURLWithPath: f.extensionPath), to: alias)
        let outcome = await f.turn(agent, cwd: cwd, lead: false, prompt: "follow up")
        guard case .failure(let error) = outcome else { Issue.record("Unsafe session started"); return }
        #expect(String(describing: error).contains("hard-linked"))
        #expect(StubPi.launches(in: URL(fileURLWithPath: cwd)).isEmpty)
    }

    @Test func onlyTheAssignedFolderAndPrivateScratchAreWritable() async throws {
        let f = try Fixture()
        let cwd = try f.cwd("Atlas (Sample) #1")
        let folder = URL(fileURLWithPath: cwd)
        let sentinel = f.root.appendingPathComponent("outside")
        try Data("unchanged".utf8).write(to: sentinel)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("escape"), withDestinationURL: f.root)
        let result = try await f.turn(AgentID(), cwd: cwd, lead: false, prompt: "assignment-boundary-test").get()
        #expect(result.hasPrefix("Hello"))
        #expect(try String(contentsOf: sentinel, encoding: .utf8) == "unchanged")
        #expect(!FileManager.default.fileExists(atPath: f.root.appendingPathComponent("child").path))
        for name in ["inside", "child"] {
            let data = try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
            #expect(data.trimmingCharacters(in: .whitespacesAndNewlines) == "ok")
        }
    }

    @Test func aReadOnlyEngineerCannotChangeItsSpaceFromToolsOrShell() async throws {
        let f = try Fixture()
        let cwd = try f.cwd("Atlas")
        let existing = URL(fileURLWithPath: cwd).appendingPathComponent("existing")
        try Data("unchanged".utf8).write(to: existing)
        // The stub answers only after it read the Space from Python and a shell and saw every write refused
        // with EPERM; any failed check ends pi and fails the turn.
        let result = try await f.turn(AgentID(), cwd: cwd, lead: false, readOnly: true, prompt: "read-only-boundary-test").get()
        #expect(result == "read-only-ok: read unchanged from python and shell; 11 writes refused")
        #expect(try String(contentsOf: existing, encoding: .utf8) == "unchanged")
        let contents = try FileManager.default.contentsOfDirectory(atPath: cwd)
        #expect(contents == ["existing"], "nothing created in the Space: \(contents)")
        #expect(!FileManager.default.fileExists(atPath: f.root.appendingPathComponent("outside").path))
    }

    @Test func aLeadIsNeverStartedReadOnly() async throws {
        let f = try Fixture()
        let agent = AgentID()
        let result = await f.turn(agent, cwd: try f.cwd("lead"), lead: true, readOnly: true, prompt: "hello")
        #expect(throws: OrchestrationError.self) { try result.get() }
        #expect(f.pid(agent) == nil, "nothing was started")
    }

    @Test func anEngineerKeepsItsCodingTools() async throws {
        let fixture = try Fixture(), agent = AgentID()
        let cwd = try fixture.cwd("engineer")
        _ = try await fixture.turn(agent, cwd: cwd, lead: false, prompt: "hello").get()
        let launch = try #require(StubPi.launches(in: URL(fileURLWithPath: cwd)).first)
        #expect(launch.env["SHEPHERD_AGENT_ID"] == agent.rawValue)
        #expect(launch.env["SHEPHERD_ORCHESTRATOR_ROLE"] == "engineer")
        #expect(!launch.argv.contains("--no-builtin-tools"))
        #expect(launch.argv.contains("--no-extensions"))
        #expect(launch.argv.filter { $0 == "-e" }.count == 1)
    }

    @Test func aRequestForADecisionFailsTheTurnClosed() async throws {
        let fixture = try Fixture(), agent = AgentID()
        let result = await fixture.turn(agent, cwd: try fixture.cwd("consent"), prompt: "ask")
        guard case .failure(let error) = result, case .consentRequested(let title)? = error as? OrchestratorTurnFailure else {
            Issue.record("expected a consent failure, got \(result)")
            return
        }
        #expect(title == "Clear session?")
        #expect(fixture.pid(agent) == nil)
    }

    @Test func aProviderErrorIsAFailureNotText() async throws {
        let fixture = try Fixture(), agent = AgentID()
        let cwd = try fixture.cwd("provider")
        try Data().write(to: URL(fileURLWithPath: cwd).appendingPathComponent("fail-turn"))
        let result = await fixture.turn(agent, cwd: cwd, prompt: "provider-error")
        #expect(throws: OrchestratorTurnFailure.provider("529 overloaded")) { try result.get() }
    }

    @Test func piExitingMidTurnFailsWithItsExit() async throws {
        let fixture = try Fixture(), agent = AgentID()
        let result = await fixture.turn(agent, cwd: try fixture.cwd("die"), prompt: "die")
        guard case .failure(let error) = result, case .exited(let code, _)? = error as? OrchestratorTurnFailure else {
            Issue.record("expected an exit failure, got \(result)")
            return
        }
        #expect(code == 3)
    }

    @Test func aRestartWaitsForTheRealWriterAndOnlyThenAdmitsTheQueuedReplacement() async throws {
        let f = try OrchestratorOwnerTests.Fixture()
        let job = try f.assign("Rowan")
        let original = try #require(f.workers.first)
        let stub = try Fixture()
        let agent = original.turn.agent
        async let active = stub.turn(agent, cwd: original.turn.folder, lead: false, prompt: "stall", marker: original.marker, receipt: original.exitReceipt)
        defer { stub.stop(agent) }
        try await eventually("the original worker to become live") {
            StubPi.launches(in: URL(fileURLWithPath: original.turn.folder)).contains { $0.env["SHEPHERD_AGENT_ID"] == agent.rawValue }
        }
        let check = ThreadProcessSweep(markers: [original.marker.uuidString])
        #expect(!check.confirmsExit())
        let effects = Locked<[OrchestratorOwner.Launch]>([])
        let owner = OrchestratorOwner(directory: f.root.appendingPathComponent("orchestrators")) { event in
            if case .launch(let launch) = event { effects.withValue { $0.append(launch) } }
        }
        owner.setModels(ScratchServer.standInModels)
        let other = OrchestratorID()
        _ = try owner.request(.message(other, operationID: UUID(), expectedRevision: 0, text: "Follow up"))
        let lead = try #require(effects.withValue { $0.first })
        _ = try owner.tool(.assign(operationID: UUID(), engineer: "Kai", expertise: "Delivery", initiative: nil,
                                   spaceID: f.space.id, title: "Inspect", prompt: "Inspect", model: nil),
                           agent: lead.turn.agent, spaces: [f.space])
        owner.confirmedExit(job.id, marker: UUID())
        #expect(try owner.request(.read(other)).assignments.first?.phase == .queued)
        #expect(effects.withValue { $0.count } == 1)
        stub.stop(agent)
        _ = await active
        // A complete scan is not always possible on macOS. Require positive
        // proof from the runner that reaped this exact activation instead.
        let receipt = try #require(original.exitReceipt)
        #expect(try Data(contentsOf: receipt) == OrchestratorOwner.exitProof(original.marker))
        #expect(stub.pid(agent) == nil)
        owner.queue.async { owner.inspectInterruptedWriters() }
        try await eventually("the new assignment to launch after a complete, empty scan") {
            effects.withValue { $0.count == 2 }
        }
        let launched = try #require(effects.withValue { $0.last })
        #expect(launched.space == f.space.id && launched.turn.assignment != job.id)
        #expect(launched.marker != original.marker)
        let state = try owner.queue.sync { try owner.request(.read(f.id)) }
        #expect(state.assignments.first?.phase == .stopped)
    }

    @Test func aSecondTurnWhileOneRunsIsRefusedAndStartsNothing() async throws {
        let fixture = try Fixture(), agent = AgentID()
        let cwd = try fixture.cwd("busy")
        async let first = fixture.turn(agent, cwd: cwd, prompt: "stall")
        try await eventually("the first pi to record its launch") {
            StubPi.launches().contains { $0.env["SHEPHERD_AGENT_ID"] == agent.rawValue }
        }
        let second = await fixture.turn(agent, cwd: cwd, prompt: "hello")
        #expect(throws: OrchestratorTurnFailure.busy) { try second.get() }
        #expect(StubPi.launches().filter { $0.env["SHEPHERD_AGENT_ID"] == agent.rawValue }.count == 1)
        fixture.stop(agent)
        _ = await first
    }

    @Test func stopInterruptsOnlyItsAgentAndDrainsItsProcess() async throws {
        let fixture = try Fixture()
        let stalled = AgentID(), working = AgentID()
        let stalledCwd = try fixture.cwd("stalled"), workingCwd = try fixture.cwd("working")
        async let stoppedTurn = fixture.turn(stalled, cwd: stalledCwd, prompt: "stall")
        async let otherTurn = fixture.turn(working, cwd: workingCwd, prompt: "slow")
        try await eventually("both pis") { fixture.pid(stalled) != nil && fixture.pid(working) != nil }
        let stalledPID = try #require(fixture.pid(stalled)), workingPID = try #require(fixture.pid(working))
        #expect(fixture.owns(stalled, stalledPID))
        #expect(!fixture.owns(working, stalledPID), "a pid speaks only for its own agent")
        #expect(!fixture.owns(stalled, stalledPID + 1))

        fixture.stop(stalled)
        let stopped = await stoppedTurn
        #expect(throws: OrchestratorTurnFailure.stopped) { try stopped.get() }
        try await eventually("the stopped pi to be gone") { fixture.isGone(stalledPID) }
        #expect(!fixture.owns(stalled, stalledPID))
        #expect(fixture.owns(working, workingPID), "the other agent's turn is untouched")

        for name in ["continue-1", "continue-2"] {
            try Data().write(to: URL(fileURLWithPath: workingCwd).appendingPathComponent(name))
        }
        #expect(try await otherTurn.get() == "Hello line\u{2028}sep world")
        try await eventually("the finished pi to be gone") { fixture.isGone(workingPID) }
    }

    @Test func aStopThatPiIgnoresStillEndsTheProcess() async throws {
        let fixture = try Fixture(), agent = AgentID()
        fixture.runner.settleGrace = .milliseconds(200)
        let cwd = try fixture.cwd("ignore")
        try Data().write(to: URL(fileURLWithPath: cwd).appendingPathComponent("ignore-abort"))
        async let turn = fixture.turn(agent, cwd: cwd, prompt: "stall")
        try await eventually("the pi") { fixture.pid(agent) != nil }
        let pid = try #require(fixture.pid(agent))
        fixture.stop(agent)
        let result = await turn
        #expect(throws: OrchestratorTurnFailure.stopped) { try result.get() }
        #expect(fixture.isGone(pid), "completion reports only once the process has exited")
    }
}
