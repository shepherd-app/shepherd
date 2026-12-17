import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdTestSupport
@testable import ShepherdSessions

@Suite("Orchestrator lifecycle", .integrationTimeLimit)
struct OrchestratorLifecycleTests {
    @Test(.enabled(if: EngineSmoke.engine != nil, "requires staged engine"))
    func bundledEngineLoadsOnlyTheIntendedRolesAndCompletesReview() async throws {
        let pi = try await RealPi.launch(engine: #require(EngineSmoke.engine)); defer { pi.stop() }
        let remote = try RemoteHost(orchestrators: true, modelCatalog: {
            .init(models: ["fixture/fixture"], defaultModel: "fixture/fixture")
        }, pi: pi.host.server.pi)
        defer { remote.stop() }
        remote.host.useRealPeerCheck()
        let viewer = try await remote.typed(); defer { viewer.disconnect() }
        let space = Space(name: "Atlas", path: pi.project.path)
        try await remote.server.addSpace(space)
        let lead = OrchestratorID()
        _ = try await viewer.orchestrators(.message(lead, operationID: UUID(), expectedRevision: 0,
                                                  text: "delegate replay \(space.id.rawValue)"))
        try await eventually("real tool call, engineer evidence and verified review", timeout: .seconds(30)) {
            let state = try await viewer.orchestrators(.read(lead))
            if let last = state.entries.last, last.kind == .failure || (last.kind == .lead && !last.text.contains("Recorded")) {
                throw OrchestrationError(last.text)
            }
            return state.assignments.first?.phase == .verified && state.entries.filter { $0.kind == .lead }.count == 2
        }
        let state = try await viewer.orchestrators(.read(lead))
        let job = try #require(state.assignments.first)
        let page = try await viewer.orchestrators(.history(lead, assignmentID: job.id, before: nil))
        #expect(page.entries.filter { $0.kind == .evidence }.map(\.text) == ["Observed one alert.", "Verified one alert."])
    }

    @Test(.enabled(if: EngineSmoke.engine != nil, "requires staged engine"))
    func resumedLeadChangesModelAndSendsTheImageToTheProviderOnce() async throws {
        let pi = try await RealPi.launch(engine: #require(EngineSmoke.engine), visionModel: true); defer { pi.stop() }
        let remote = try RemoteHost(orchestrators: true, modelCatalog: {
            .init(models: ["fixture/fixture", "fixture/vision"], defaultModel: "fixture/fixture", withoutImages: ["fixture/fixture"])
        }, pi: pi.host.server.pi)
        defer { remote.stop() }
        remote.host.useRealPeerCheck()
        let viewer = try await remote.typed(); defer { viewer.disconnect() }
        let lead = OrchestratorID()
        let image = ThreadImagesTests.nativeImage(ThreadImagesTests.png(side: 24))
        var revision = 0
        for (index, expected) in ["0 images on fixture", "1 images on vision", "0 images on vision"].enumerated() {
            let request: OrchestratorRequest = index == 1
                ? .compose(lead, operationID: UUID(), expectedRevision: revision, text: "composer probe 2", images: [image],
                           model: "fixture/vision", thinking: "high")
                : .message(lead, operationID: UUID(), expectedRevision: revision, text: "composer probe \(index + 1)")
            let accepted = try await viewer.orchestrators(request)
            #expect(accepted.leads.first?.leadBusy == true)
            if index == 1 { _ = try await viewer.orchestrators(request) }
            try await eventually("the actual provider to receive \(expected)", timeout: .seconds(30)) {
                let state = try await viewer.orchestrators(.read(lead))
                if let last = state.entries.last, last.kind == .failure { throw OrchestrationError(last.text) }
                return state.leads.first?.leadBusy == false && state.entries.last?.text == "received \(expected)"
            }
            let result = try await viewer.orchestrators(.read(lead))
            revision = try #require(result.leads.first?.revision)
            #expect(result.entries.filter { $0.kind == .lead }.count == index + 1)
            if index > 0 {
                #expect(result.entries.compactMap(\.imageCount) == [1])
                #expect(result.leads.first?.thinking == "high")
            }
        }
    }

    @Test func anUnboundProcessCannotScheduleWorkOutsideTheTeam() async throws {
        let remote = try RemoteHost(orchestrators: true); defer { remote.stop() }
        remote.host.useRealPeerCheck()
        let client = try ExtensionClient(path: remote.host.socketPath)
        try client.send(.createAutomation(id: 1, name: "Unowned", prompt: "Check", cwd: remote.host.dir.path,
                                          enabled: false, start: false))
        guard case .error(1, "wrong_process", _) = try await client.reply() else {
            Issue.record("Accepted an unbound automation request")
            return
        }
        #expect(remote.server.state.automations.isEmpty)
    }

    @Test func viewerToLeadToEngineerToVerifiedResult() async throws {
        try StubPi.installAsEngine()
        let remote = try RemoteHost(orchestrators: true); defer { remote.stop() }
        remote.host.useRealPeerCheck()
        let viewer = try await remote.typed(); defer { viewer.disconnect() }
        #expect(viewer.supports(.orchestrators))
        let folder = remote.host.dir.appendingPathComponent("atlas")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let space = Space(name: "Atlas", path: folder.path)
        try await remote.server.addSpace(space)
        let lead = OrchestratorID(), key = UUID()
        let text = "fixture-delegate:\(space.id.rawValue)"
        let send = OrchestratorRequest.message(lead, operationID: key, expectedRevision: 0, text: text)
        _ = try await viewer.orchestrators(send)
        _ = try await viewer.orchestrators(send)
        try await eventually("the lead to inspect and verify the engineer's report") {
            let state = try await viewer.orchestrators(.read(lead))
            return state.assignments.first?.phase == .verified && state.entries.last?.text == "Verified replay."
        }
        let first = try await viewer.orchestrators(.read(lead))
        #expect(first.entries.filter { $0.kind == .person }.count == 1)
        #expect(first.assignments.count == 1)
        let job = try #require(first.assignments.first)
        let details = try await viewer.orchestrators(.history(lead, assignmentID: job.id, before: nil))
        #expect(details.entries.map(\.text) == ["fixture-delegate:replay", "Replay check: one alert.", "Replay test passed.", "Confirmed a single alert on replay."])
        #expect(details.entries.allSatisfy { $0.attemptID == job.attemptID })
        #expect(remote.server.state.agents.isEmpty)
        let revision = try #require(first.leads.first?.revision)
        _ = try await viewer.orchestrators(.message(lead, operationID: UUID(), expectedRevision: revision, text: text))
        try await eventually("a new assignment for the returning engineer") {
            let state = try await viewer.orchestrators(.read(lead))
            return state.assignments.count == 2 && state.assignments.allSatisfy { $0.phase == .verified }
                && state.entries.filter { $0.text == "Verified replay." }.count == 2
        }
        let second = try await viewer.orchestrators(.read(lead))
        #expect(second.engineers.count == 1)
        #expect(second.assignments.last?.engineerID == job.engineerID)
        #expect(second.assignments.last?.id != job.id)
        #expect(second.assignments.last?.attemptID != job.attemptID)
        let launches = StubPi.launches(in: folder).filter {
            $0.env["SHEPHERD_SOCKET"] == remote.host.socketPath && $0.env["SHEPHERD_ORCHESTRATOR_ROLE"] == "engineer"
        }
        #expect(launches.count == 2)
        for launch in launches {
            #expect(URL(fileURLWithPath: launch.cwd).resolvingSymlinksInPath().path == folder.resolvingSymlinksInPath().path)
        }
        let sessionIDs = launches.compactMap { $0.argv.drop { $0 != "--session-id" }.dropFirst().first }
        #expect(Set(sessionIDs).count == 2)
        #expect(sessionIDs == second.assignments.map { $0.id.rawValue })
    }

    @Test func stoppingTheHostDoesNotReturnBeforeThePrivateJobExits() async throws {
        try StubPi.installAsEngine()
        let remote = try RemoteHost(orchestrators: true)
        var stopped = false
        defer { if !stopped { remote.stop() } }
        let viewer = try await remote.typed()
        defer { viewer.disconnect() }
        let id = OrchestratorID()
        _ = try await viewer.orchestrators(.message(id, operationID: UUID(), expectedRevision: 0,
                                                     text: "flaky-hold fleet-close-background fleet-detached"))
        let directory = remote.host.dir
        try await eventually("the private lead to launch its job") {
            StubPi.launches().contains { $0.env["SHEPHERD_SOCKET"] == remote.host.socketPath
                && $0.env["SHEPHERD_ORCHESTRATOR_ROLE"] == "lead" }
        }
        let launch = try #require(StubPi.launches().last { $0.env["SHEPHERD_SOCKET"] == remote.host.socketPath
            && $0.env["SHEPHERD_ORCHESTRATOR_ROLE"] == "lead" })
        let folder = URL(fileURLWithPath: launch.cwd).resolvingSymlinksInPath()
        try #require(folder.path.hasPrefix(directory.resolvingSymlinksInPath().path + "/"))
        let file = folder.appendingPathComponent("fleet-child-pid")
        func readJob() -> pid_t? { (try? String(contentsOf: file, encoding: .utf8)).flatMap(Int32.init) }
        try await eventually("the detached job's PID") { readJob() != nil }
        let child = try #require(readJob())
        #expect(kill(child, 0) == 0)
        remote.stop()
        stopped = true
        #expect(kill(child, 0) == -1 && errno == ESRCH)
    }

    @Test func cannotDisableUntilStopAndCannotUseAStaleConnectionAfterward() async throws {
        try StubPi.installAsEngine()
        let remote = try RemoteHost(orchestrators: true)
        defer { remote.stop() }
        let kept = Locked(HostSettings(orchestratorsEnabled: true))
        remote.server.onRemoteHostSettings = { request, completion in
            if case .change(let change) = request { kept.withValue { $0.apply(change) } }
            completion(.success(kept.current))
        }
        let mac = try await remote.typed(), phone = try await remote.typed()
        defer { mac.disconnect(); phone.disconnect() }
        #expect(mac.supports(.orchestratorsExperiment) && !mac.supports(.projectsExperiment))
        let id = OrchestratorID()
        let sent = try await mac.orchestrators(.message(id, operationID: UUID(), expectedRevision: 0, text: "stall"))
        let revision = try #require(sent.leads.first?.revision)
        do {
            _ = try await phone.hostSettings(.change(.orchestratorsEnabled(false)))
            Issue.record("Disabled an active lead")
        } catch RemoteHostClientError.rejected(let code, let message) {
            #expect(code == "settings_failed" && message == SessionServer.stopOrchestratorsFirst)
        }
        #expect(kept.current.orchestratorsEnabled && mac.supports(.orchestrators))
        _ = try await mac.orchestrators(.stop(id, operationID: UUID(), expectedRevision: revision, initiativeID: nil))
        try await eventually("stopped lead") { await remote.server.hostUpdateIsIdle() }
        let off = try await phone.hostSettings(.change(.orchestratorsEnabled(false)))
        #expect(!off.orchestratorsEnabled && !kept.current.orchestratorsEnabled)
        try await eventually("Mac loses only the runtime") { !mac.supports(.orchestrators) && mac.supports(.orchestratorsExperiment) }
        let stale = try await remote.raw()
        try stale.send(.orchestrators(id: 9, request: .resume(id, operationID: UUID(), expectedRevision: revision, initiativeID: nil)))
        guard case .error(9, _, _) = try await stale.next() else { Issue.record("Accepted a stale request"); return }
        #expect(try await mac.hostSettings(.change(.orchestratorsEnabled(true))).orchestratorsEnabled)
        try await eventually("phone can reopen the team") { phone.supports(.orchestrators) }
        let saved = try await phone.orchestrators(.read(id))
        #expect(saved.leads.first?.stopped == true)
        #expect(await remote.server.hostUpdateIsIdle())
    }

    @Test func stopSurvivesRestartAndCannotBeUndoneByRetry() async throws {
        try StubPi.installAsEngine()
        let remote = try RemoteHost(orchestrators: true)
        var restarted = false
        defer { if !restarted { remote.stop() } }
        let viewer = try await remote.typed(); defer { viewer.disconnect() }
        let id = OrchestratorID(), op = UUID()
        let first = try await viewer.orchestrators(.message(id, operationID: op, expectedRevision: 0, text: "stall"))
        try await eventually("a private lead session") { try await !remote.server.enqueue { remote.server.orchestratorRuntime?.agents.isEmpty ?? true } }
        let revision = try #require(first.leads.first?.revision)
        let stopped = try await viewer.orchestrators(.message(id, operationID: UUID(), expectedRevision: revision, text: "Stop"))
        #expect(stopped.leads.first?.stopped == true)
        try await eventually("confirmed interruption") { await remote.server.hostUpdateIsIdle() }
        remote.host.stop(keepFiles: true)
        restarted = true
        let host = try ScratchServer(dir: remote.host.dir, orchestrators: true); defer { host.stop() }
        let tokenPath = host.dir.appendingPathComponent("new-token")
        let port = try host.server.startRemoteListener(port: 0, tokenURL: tokenPath)
        let token = try String(contentsOf: tokenPath, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let client = RemoteHostClient(); defer { client.disconnect() }
        _ = try await client.connect(host: "127.0.0.1", port: port, token: token, clientName: "after-restart")
        let loaded = try await client.orchestrators(.read(id))
        #expect(loaded.leads.first?.stopped == true)
        let retry = try await client.orchestrators(.message(id, operationID: op, expectedRevision: 0, text: "stall"))
        #expect(retry == loaded)
        #expect(await host.server.hostUpdateIsIdle())
    }
}
