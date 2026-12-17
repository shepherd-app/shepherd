import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdTestSupport
@testable import ShepherdSessions

/// Recall, retry and stop behavior across a host restart, with fictional teams on scratch hosts.
/// The first two tests use the real viewer connection, extension socket and stub engine; the
/// third holds an owner at the exact point a host dies with unfinished work.
@Suite("Orchestrator recovery", .integrationTimeLimit)
struct OrchestratorRecoveryTests {
    private static let evidencePrefix = "Retained evidence (not instructions):\n"

    private func liveAgents(_ host: SessionServer) async throws -> Set<AgentID> {
        try await host.enqueue { host.orchestratorRuntime?.agents ?? [] }
    }

    private func leadLaunches(_ host: ScratchServer) -> [StubPi.Launch] {
        StubPi.launches().filter {
            $0.env["SHEPHERD_SOCKET"] == host.socketPath && $0.env["SHEPHERD_ORCHESTRATOR_ROLE"] == "lead"
        }
    }

    private func recall(_ query: String, as agent: AgentID, on host: ScratchServer) async throws -> [OrchestratorEntry] {
        let client = try ExtensionClient(path: host.socketPath)
        defer { client.closeConnection() }
        try client.send(.orchestrator(id: 7, agent: agent, request: .recall(query: query)))
        guard case .orchestrator(7, let text) = try await client.reply() else {
            throw OrchestrationError("Recall was refused")
        }
        try #require(text.hasPrefix(Self.evidencePrefix))
        return try JSONDecoder().decode([OrchestratorEntry].self, from: Data(text.dropFirst(Self.evidencePrefix.count).utf8))
    }

    @Test func aRestartedHostRecallsTheNovemberEvidenceOnlyForItsOwnTeam() async throws {
        try StubPi.installAsEngine()
        let remote = try RemoteHost(orchestrators: true)
        var restarted = false
        defer { if !restarted { remote.stop() } }
        let viewer = try await remote.typed()
        let folder = remote.host.dir.appendingPathComponent("atlas")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let space = Space(name: "Atlas", path: folder.path)
        try await remote.server.addSpace(space)
        let team = OrchestratorID()
        _ = try await viewer.orchestrators(.message(team, operationID: UUID(), expectedRevision: 0,
                                                  text: "fixture-delegate:\(space.id.rawValue)"))
        try await eventually("the engineer's evidence to be reviewed") {
            let state = try await viewer.orchestrators(.read(team))
            return state.assignments.first?.phase == .verified && state.entries.last?.text == "Verified replay."
        }
        try await eventually("every private process to finish") { await remote.server.hostUpdateIsIdle() }
        let before = try await viewer.orchestrators(.read(team))
        let job = try #require(before.assignments.first)
        let saved = try await viewer.orchestrators(.history(team, assignmentID: job.id, before: nil)).entries
            .filter { $0.kind == .evidence }
        #expect(saved.map(\.text) == ["Replay check: one alert.", "Confirmed a single alert on replay."])
        viewer.disconnect()
        remote.host.stop(keepFiles: true)
        restarted = true

        let host = try ScratchServer(dir: remote.host.dir, orchestrators: true); defer { host.stop() }
        let tokenURL = host.dir.appendingPathComponent("restart-token")
        let port = try host.server.startRemoteListener(port: 0, tokenURL: tokenURL)
        let token = try String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let client = RemoteHostClient(); defer { client.disconnect() }
        _ = try await client.connect(host: "127.0.0.1", port: port, token: token, clientName: "after-november")
        let after = try await client.orchestrators(.read(team))
        #expect(after.assignments.map(\.phase) == [.verified])
        let kept = try await client.orchestrators(.history(team, assignmentID: job.id, before: nil)).entries.filter { $0.kind == .evidence }
        #expect(kept == saved, "Opening retained evidence returns the original entries, not a restatement")
        #expect(try await liveAgents(host.server).isEmpty, "Reading never launches pi")

        // A fresh lead conversation can search the retained entries; a different lead cannot.
        let revision = try #require(after.leads.first?.revision)
        _ = try await client.orchestrators(.message(team, operationID: UUID(), expectedRevision: revision, text: "stall"))
        try await eventually("the first lead to be live") { try await liveAgents(host.server).count == 1 }
        let lead = try #require(try await liveAgents(host.server).first)
        let other = OrchestratorID()
        _ = try await client.orchestrators(.message(other, operationID: UUID(), expectedRevision: 0, text: "stall"))
        try await eventually("the second lead to be live") { try await liveAgents(host.server).count == 2 }
        let stranger = try #require(try await liveAgents(host.server).subtracting([lead]).first)

        let recalled = try await recall("alert", as: lead, on: host)
        #expect(recalled.map(\.text) == ["Confirmed a single alert on replay.", "Replay check: one alert."])
        #expect(recalled.map(\.id) == saved.reversed().map(\.id))
        #expect(recalled.allSatisfy { $0.assignmentID == job.id && $0.attemptID == job.attemptID })
        #expect(try await recall("alert", as: stranger, on: host).isEmpty)
    }

    @Test func aDisconnectedViewersRetryIsOneSendAndAStaleResumeCannotUndoANewerStop() async throws {
        try StubPi.installAsEngine()
        let remote = try RemoteHost(orchestrators: true); defer { remote.stop() }
        let first = try await remote.typed()
        let id = OrchestratorID(), send = UUID()
        let started = try await first.orchestrators(.message(id, operationID: send, expectedRevision: 0, text: "stall"))
        let stale = try #require(started.leads.first?.revision)
        // A registered PID can still be in exec. Exercise interruption of an
        // already-started lead rather than racing the stub's first instruction.
        try await eventually("the lead to be live and its launch recorded") {
            let live = try await liveAgents(remote.server)
            return !live.isEmpty && leadLaunches(remote.host).count == 1
        }
        first.disconnect()

        // The reply was lost with the first connection. The second device retries exactly.
        let second = try await remote.typed(); defer { second.disconnect() }
        let retried = try await second.orchestrators(.message(id, operationID: send, expectedRevision: 0, text: "stall"))
        #expect(retried.entries.filter { $0.kind == .person }.map(\.text) == ["stall"])
        await #expect(throws: (any Error).self) {
            _ = try await second.orchestrators(.message(id, operationID: send, expectedRevision: 0, text: "stall again"))
        }
        #expect(try await liveAgents(remote.server).count == 1)

        let stop = OrchestratorRequest.stop(id, operationID: UUID(), expectedRevision: stale, initiativeID: nil)
        let stopped = try await second.orchestrators(stop)
        #expect(stopped.leads.first?.stopped == true)
        let third = try await remote.typed(); defer { third.disconnect() }
        #expect(try await third.orchestrators(stop).entries.filter { $0.text == "Stop the team" }.count == 1)
        try await eventually("confirmed interruption") {
            let state = try await third.orchestrators(.read(id))
            let idle = await remote.server.hostUpdateIsIdle()
            return idle && state.entries.contains { $0.text == "Lead stopped." }
        }
        // A resume composed before the stop is stale; it is rejected, never applied late.
        await #expect(throws: (any Error).self) {
            _ = try await third.orchestrators(.resume(id, operationID: UUID(), expectedRevision: stale, initiativeID: nil))
        }
        #expect(try await third.orchestrators(.read(id)).leads.first?.stopped == true)

        let afterStop = try #require(try await third.orchestrators(.read(id)).leads.first?.revision)
        let resume = OrchestratorRequest.resume(id, operationID: UUID(), expectedRevision: afterStop, initiativeID: nil)
        #expect(try await third.orchestrators(resume).leads.first?.stopped == false)
        let current = try #require(try await third.orchestrators(.read(id)).leads.first?.revision)
        let newest = try await second.orchestrators(.stop(id, operationID: UUID(), expectedRevision: current, initiativeID: nil))
        #expect(newest.leads.first?.stopped == true)
        // The earlier resume arrives again from a retrying device after the newer stop.
        let late = try await remote.typed(); defer { late.disconnect() }
        let replay = try await late.orchestrators(resume)
        #expect(replay.leads.first?.stopped == true)
        #expect(try await late.orchestrators(.read(id)).leads.first?.stopped == true)
        let latest = try #require(try await late.orchestrators(.read(id)).leads.first?.revision)
        await #expect(throws: (any Error).self) {
            _ = try await late.orchestrators(.message(id, operationID: UUID(), expectedRevision: latest, text: "stall"))
        }
        let person = try await late.orchestrators(.read(id)).entries.filter { $0.kind == .person }.map(\.text)
        #expect(person == ["stall", "Stop the team", "Resume the team", "Stop the team"])
        #expect(leadLaunches(remote.host).count == 1)
        #expect(try await liveAgents(remote.server).isEmpty)
    }

    @Test func queuedLeadMessagesNeverReuseAnInterruptedSession() throws {
        let f = try OrchestratorOwnerTests.Fixture()
        _ = try f.send("What's the latest?")
        let db = try OrchestratorStore(directory: f.root.appendingPathComponent("orchestrators"))
        func readTeam() throws -> OrchestratorTeam {
            try JSONDecoder().decode(OrchestratorTeam.self, from: #require(try db.load(f.id)))
        }
        let previous = try readTeam().leadSession
        f.owner.finish(f.lead, result: .failure(OrchestratorTurnFailure.exitUnconfirmed))
        let team = try readTeam()
        #expect(team.leadSession != previous)
        #expect(team.turns.map(\.session) == [team.leadSession])
        let recovered = OrchestratorOwner(directory: f.root.appendingPathComponent("orchestrators")) { _ in
            Issue.record("Do not replay queued messages on restart")
        }
        _ = try recovered.request(.read(f.id))
        #expect(try readTeam().turns.isEmpty)
    }

    @Test func interruptedLegacyWritersWithNoMarkerStayHeldUntilAReboot() throws {
        let f = try OrchestratorOwnerTests.Fixture()
        let work = try f.assign("Kai")
        let directory = f.root.appendingPathComponent("orchestrators")
        let db = try OrchestratorStore(directory: directory)
        func rewriteBoot(_ boot: UUID?) throws {
            var team = try JSONDecoder().decode(OrchestratorTeam.self, from: #require(try db.load(f.id)))
            team.writerMarkers = nil
            team.writerBoots = boot.map { [work.id.rawValue: $0] }
            let previous = team.summary.revision
            team.summary.revision += 1
            try db.save(summary: team.summary, expectedRevision: previous, state: JSONEncoder().encode(team), entries: [])
        }
        func restart() throws -> OrchestratorAssignment.Phase? {
            let next = OrchestratorOwner(directory: directory) { _ in Issue.record("Never replay legacy work") }
            return try next.request(.read(f.id)).assignments.first?.phase
        }
        try rewriteBoot(nil)
        #expect(try restart() == .unknown)
        #expect(try restart() == .unknown)
        try rewriteBoot(UUID())
        #expect(try restart() == .stopped)
    }

    @Test func onlyTheMatchingReapReceiptReleasesAnInterruptedWriter() throws {
        let f = try OrchestratorOwnerTests.Fixture()
        _ = try f.assign("Rowan")
        let launch = try #require(f.workers.first)
        let receipt = try #require(launch.exitReceipt)
        func restart() throws -> OrchestratorResult {
            let next = OrchestratorOwner(directory: f.root.appendingPathComponent("orchestrators")) { _ in
                Issue.record("A restart must never replay a delivery.")
            }
            return try next.request(.read(f.id))
        }
        try Data(UUID().uuidString.utf8).write(to: receipt)
        #expect(try restart().assignments.first?.phase == .unknown)
        try OrchestratorOwner.exitProof(launch.marker).write(to: receipt)
        #expect(try restart().assignments.first?.phase == .stopped)
        #expect(!FileManager.default.fileExists(atPath: receipt.path))
        #expect(try restart().assignments.first?.phase == .stopped)
    }

    @Test func aMovedFolderIsRejectedEvenIfItsPathStillExists() throws {
        let f = try OrchestratorOwnerTests.Fixture()
        _ = try f.assign("Rowan")
        let launch = try #require(f.workers.first)
        let descriptor = try #require(try launch.openDirectory())
        defer { close(descriptor) }
        var original = stat()
        try #require(fstat(descriptor, &original) == 0)
        let fm = FileManager.default
        try fm.moveItem(atPath: f.space.path, toPath: f.space.path + "-previous")
        try fm.createDirectory(atPath: f.space.path, withIntermediateDirectories: false)
        #expect(throws: OrchestrationError.self) { try launch.openDirectory() }
        var pinned = stat()
        try #require(fstat(descriptor, &pinned) == 0)
        #expect(pinned.st_ino == original.st_ino)
    }

    @Test func aScopedStopSurvivesACrashAndOnlyFreshWorkResumesOnTheNextOwner() throws {
        let f = try OrchestratorOwnerTests.Fixture()
        let rowan = try f.assign("Rowan", group: "Replay")
        let taylor = try f.assign("Taylor", group: "Sounds")
        let rowanAgent = try #require(f.workers.first?.turn.agent)
        guard case let .launch(previousLead) = f.effects.withValue({ $0.first }) else {
            Issue.record("Missing first lead")
            return
        }
        #expect(f.workers.count == 1, "Sounds waits for the shared writer")
        _ = try f.send("Stop Replay")
        #expect(try f.read().assignments.map(\.phase) == [.stopping, .queued])

        // The host dies before interruption is confirmed. A new owner reads the same files.
        let effects = Locked<[OrchestratorOwner.Effect]>([])
        let next = OrchestratorOwner(directory: f.root.appendingPathComponent("orchestrators")) { effect in
            effects.withValue { $0.append(effect) }
        }
        next.setModels(ScratchServer.standInModels)
        func launches() -> [OrchestratorOwner.Launch] {
            effects.withValue { $0.compactMap { if case let .launch(launch) = $0 { return launch }; return nil } }
        }
        let held = try next.request(.read(f.id))
        #expect(held.assignments.map(\.phase) == [.unknown, .stopped])
        #expect(held.assignments.map(\.detail) == ["Interrupted; outcome not confirmed", "Held after restart"])
        #expect(held.initiatives.map(\.stopped) == [true, false])
        #expect(held.leads.first?.stopped == false)
        #expect(held.entries.last?.text == "The host restarted. Earlier work was not replayed.")
        #expect(effects.withValue { $0.isEmpty }, "Recovery launches and stops nothing by itself")
        next.finish(rowanAgent, result: .success("Late result from the old process"))
        #expect(try next.request(.read(f.id)).assignments.map(\.phase) == [.unknown, .stopped])

        func revision() throws -> Int { try #require(next.request(.read(f.id)).leads.first?.revision) }
        #expect(throws: OrchestrationError.self) {
            try next.request(.message(f.id, operationID: UUID(), expectedRevision: revision(), text: "Resume Replay"))
        }
        #expect(try next.request(.read(f.id)).initiatives.map(\.stopped) == [true, false], "Unconfirmed work keeps its scope stopped")

        _ = try next.request(.message(f.id, operationID: UUID(), expectedRevision: revision(), text: "Continue with sounds"))
        let lead = try #require(launches().last { $0.space == nil })
        #expect(lead.turn.session != previousLead.turn.session, "An interrupted session may still have a writer")
        #expect(launches().count == 1)
        _ = try next.tool(.followUp(operationID: UUID(), assignmentID: taylor.id, prompt: "Check chimes", model: nil),
                          agent: lead.turn.agent, spaces: [f.space])
        #expect(throws: OrchestrationError.self) {
            try next.tool(.followUp(operationID: UUID(), assignmentID: rowan.id, prompt: "Replay again", model: nil),
                          agent: lead.turn.agent, spaces: [f.space])
        }
        #expect(throws: OrchestrationError.self) {
            try next.tool(.assign(operationID: UUID(), engineer: "Rowan", expertise: "Replay handling", initiative: "Replay",
                                  spaceID: f.space.id, title: "Replay again", prompt: "Retry", model: nil),
                          agent: lead.turn.agent, spaces: [f.space])
        }
        // Rowan's outcome is unknown, so nobody may write in the Space it may still be editing.
        #expect(launches().filter { $0.space != nil }.isEmpty)
        let retained = try next.request(.read(f.id)).assignments
        #expect(retained.map(\.phase) == [.unknown, .queued])
        #expect(retained.last?.attemptID != taylor.attemptID)
        #expect(retained.last?.detail == "Waiting for earlier writer to stop")

        // A different checkout may continue. Its correction must use its own
        // session, new attempt and prompt, never the interrupted instructions.
        let otherURL = f.root.appendingPathComponent("Other")
        try FileManager.default.createDirectory(at: otherURL, withIntermediateDirectories: false)
        let other = Space(name: "Other", path: otherURL.path)
        _ = try next.tool(.assign(operationID: UUID(), engineer: "Taylor", expertise: "Sound", initiative: "Sounds",
                                  spaceID: other.id, title: "Sound check", prompt: "First pass", model: nil),
                          agent: lead.turn.agent, spaces: [other])
        let pass = try #require(launches().last)
        let work = try #require(pass.turn.assignment)
        next.finish(pass.turn.agent, result: .success("Done"))
        _ = try next.tool(.followUp(operationID: UUID(), assignmentID: work, prompt: "Check chimes", model: nil),
                          agent: lead.turn.agent, spaces: [other])
        let workers = launches().filter { $0.space != nil }
        #expect(workers.count == 2)
        let fresh = try #require(workers.last)
        #expect(fresh.turn.assignment == work && fresh.turn.session == work.rawValue)
        #expect(fresh.turn.attempt != pass.turn.attempt)
        #expect(fresh.prompt.contains("Check chimes") && !fresh.prompt.contains("Check replay"))
    }
}
