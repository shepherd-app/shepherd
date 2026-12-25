import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

/// Automations over the listener: every change a remote client asks for reaches the same
/// handler an agent's `automation_*` tools reach, the host checks what it can before asking,
/// and the runs it keeps follow each automation's agent across agents and launches.
@Suite("Remote automations", .integrationTimeLimit)
struct RemoteAutomationTests {
    static let draft = RemoteAutomationDraft(name: "  Nightly dry run ", prompt: "Run every migration", cwd: "", enabled: false)

    /// A host with one automation, a hidden space for its runs, and a handler that answers like
    /// the app's for the requests the test needs (it records every one).
    struct Host {
        let remote: RemoteHost
        let automation: Automation
        let runSpace: Space
        let folder: URL
        let seen = Locked<[AutomationRequest]>([])

        init() async throws {
            remote = try RemoteHost()
            folder = try makeScratchDirectory("repo")
            runSpace = Space(name: "Automations", path: "~", hidden: true)
            automation = Automation(name: "watch CI", prompt: "watch", cwd: folder.path, enabled: true)
            try await remote.host.seed(ShepherdState(spaces: [runSpace], automations: [automation]))
            let (server, seen) = (remote.server, seen)
            server.onAutomationRequest = { request, respond in
                seen.withValue { $0.append(request) }
                // The server takes the answer from any thread.
                nonisolated(unsafe) let respond = respond
                Task {
                    do {
                        switch request {
                        case .update(let id, _, _, _, let enabled, _):
                            if var saved = server.state.automations.first(where: { $0.id == id }), let enabled {
                                saved.enabled = enabled
                                try await server.updateAutomation(saved)
                            }
                        case .create(let automation, _): try await server.addAutomation(automation)
                        case .delete(let id): try await server.removeAutomation(id)
                        case .start, .stop, .list: break
                        }
                        respond(.ok)
                    } catch {
                        respond(.failed(code: "failed", message: String(describing: error)))
                    }
                }
            }
        }

        func stop() {
            remote.stop()
            try? FileManager.default.removeItem(at: folder)
        }
    }

    // MARK: - Changes

    enum Change: String, CaseIterable, CustomTestStringConvertible {
        case switchOff, run, stop, edit, delete
        var testDescription: String { rawValue }
    }

    /// Each change travels as the matching `AutomationRequest`, and the host answers ok.
    @Test(arguments: Change.allCases)
    func aChangeReachesTheAutomationHandler(_ change: Change) async throws {
        let h = try await Host()
        defer { h.stop() }
        let client = try await h.remote.typed()
        defer { client.disconnect() }
        let id = h.automation.id
        var draft = Self.draft
        draft.cwd = h.folder.path

        let expected: AutomationRequest
        switch change {
        case .switchOff:
            try await client.automation(id, request: .setEnabled(enabled: false))
            expected = .update(automationID: id, name: nil, prompt: nil, cwd: nil, enabled: false)
            #expect(h.remote.server.state.automations.map(\.enabled) == [false])
        case .run:
            try await client.automation(id, request: .run)
            expected = .start(automationID: id)
        case .stop:
            try await client.automation(id, request: .stop)
            expected = .stop(automationID: id)
        case .edit:
            try await client.automation(id, request: .update(draft: draft))
            expected = .update(automationID: id, name: "Nightly dry run", prompt: "Run every migration", cwd: h.folder.path,
                               enabled: false)
        case .delete:
            try await client.automation(id, request: .delete)
            expected = .delete(automationID: id)
            #expect(h.remote.server.state.automations.isEmpty)
        }
        #expect(h.seen.current == [expected])
    }

    /// A new automation is saved under the id the client minted, trimmed, and not started.
    @Test func createSavesUnderTheClientsIDWithoutStartingARun() async throws {
        let h = try await Host()
        defer { h.stop() }
        let client = try await h.remote.typed()
        defer { client.disconnect() }
        let minted = AutomationID()
        var draft = Self.draft
        draft.cwd = h.folder.path

        try await client.automation(minted, request: .create(draft: draft))

        let saved = Automation(id: minted, name: "Nightly dry run", prompt: "Run every migration", cwd: h.folder.path, enabled: false)
        #expect(h.seen.current == [.create(automation: saved, start: false)])
        #expect(h.remote.server.state.automations.last == saved)
        try await eventually("the new automation to broadcast") { h.remote.host.broadcasts.current.last?.automations.last == saved }
    }

    /// What the host can check itself never reaches the handler.
    @Test(arguments: [
        ("blank name", "invalid_automation"), ("blank prompt", "invalid_automation"), ("missing folder", "no_such_directory"),
        ("relative folder", "no_such_directory"), ("existing id", "conflict"), ("unknown automation", "no_such_automation"),
    ])
    func theHostRefusesWhatItCanCheck(_ scenario: String, code: String) async throws {
        let h = try await Host()
        defer { h.stop() }
        let raw = try await h.remote.raw()
        var draft = Self.draft
        draft.cwd = h.folder.path
        var target = AutomationID()
        switch scenario {
        case "blank name": draft.name = "  \n"
        case "blank prompt": draft.prompt = " "
        case "missing folder": draft.cwd = "/definitely/not/a/dir"
        case "relative folder": draft.cwd = "repo"
        case "existing id": target = h.automation.id
        default: break
        }
        let request: RemoteAutomationRequest = scenario == "unknown automation" ? .run : .create(draft: draft)

        try raw.send(.automation(id: 7, automationID: target, request: request))

        guard case .error(7, let replied, _) = try await raw.next() else { Issue.record("expected an error"); return }
        #expect(replied == code)
        #expect(h.seen.current.isEmpty)
        #expect(h.remote.server.state.automations == [h.automation])
    }

    /// A loop's id names its folder, so the host takes only a plain name.
    @Test(arguments: ["", ".", "..", "../decoy", "a/b", "/decoy", "x\0y", "x\u{600}/..", "/\u{301}"])
    func theHostRefusesAnIdThatCannotNameAFolder(_ raw: String) async throws {
        let h = try await Host()
        defer { h.stop() }
        let client = try await h.remote.raw()
        var draft = Self.draft
        draft.cwd = h.folder.path

        try client.send(.automation(id: 7, automationID: AutomationID(rawValue: raw), request: .create(draft: draft)))

        guard case .error(7, let code, _) = try await client.next() else { Issue.record("expected an error"); return }
        #expect(code == "invalid_automation")
        #expect(h.seen.current.isEmpty)
        #expect(h.remote.server.state.automations == [h.automation])
    }

    /// The disk ignores case, so two such loops would share one folder.
    @Test func theHostRefusesAnIdThatDiffersOnlyInCase() async throws {
        let h = try await Host()
        defer { h.stop() }
        var saved = h.automation
        saved.id = AutomationID(rawValue: "nightly")
        try await h.remote.host.seed(ShepherdState(spaces: [h.runSpace], automations: [saved]))
        var other = saved
        other.id = AutomationID(rawValue: "Nightly")

        await #expect(throws: (any Error).self) { try await h.remote.server.addAutomation(other) }
        #expect(h.remote.server.state.automations == [saved])
    }

    @Test func aNoteForASavedLoopWithABadIdIsRefused() async throws {
        let h = try await Host()
        defer { h.stop() }
        var bad = h.automation
        bad.id = AutomationID(rawValue: "../decoy")
        bad.loop = LoopSpec(goal: "No open bugs")
        try await h.remote.host.seed(ShepherdState(spaces: [h.runSpace], automations: [bad]))
        let raw = try await h.remote.raw()

        try raw.send(.automation(id: 5, automationID: bad.id, request: .addNote(text: "n")))

        guard case .error(5, let code, _) = try await raw.next() else { Issue.record("expected a refusal"); return }
        #expect(code == "invalid_automation")
    }

    /// A state file that already holds such an id still loads, and deleting the loop takes it off the list without removing a folder.
    @Test func deletingASavedLoopWithABadIdRemovesNoFolder() async throws {
        let h = try await Host()
        defer { h.stop() }
        // `loops/../decoy` is a folder of the host's own temporary directory.
        let decoy = h.remote.host.dir.appendingPathComponent("decoy/keep")
        try FileManager.default.createDirectory(at: decoy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: decoy)
        try FileManager.default.createDirectory(at: h.remote.host.dir.appendingPathComponent("loops"), withIntermediateDirectories: true)
        var bad = h.automation
        bad.id = AutomationID(rawValue: "../decoy")
        try await h.remote.host.seed(ShepherdState(spaces: [h.runSpace], automations: [bad]))
        #expect(h.remote.server.state.automations == [bad])
        let client = try await h.remote.typed()
        defer { client.disconnect() }

        try await client.automation(bad.id, request: .delete)
        h.remote.server.loopStore.flush()

        #expect(h.remote.server.state.automations.isEmpty)
        #expect(FileManager.default.fileExists(atPath: decoy.path))
    }

    @Test func aHostWithoutTheAppRefusesChangesButStillReadsRuns() async throws {
        let h = try await Host()
        defer { h.stop() }
        h.remote.server.onAutomationRequest = nil
        let raw = try await h.remote.raw()

        try raw.send(.automation(id: 3, automationID: h.automation.id, request: .run))
        guard case .error(3, "unsupported", _) = try await raw.next() else { Issue.record("expected unsupported"); return }
        try raw.send(.automation(id: 4, automationID: h.automation.id, request: .runs))
        #expect(try await raw.next() == .automationResult(id: 4, result: .runs([])))
    }

    /// A run history the host can't read is an error naming the file, never an empty list, and
    /// the file stays as it was until someone repairs it.
    @Test func aDamagedRunHistoryAnswersWithAnErrorNamingTheFileUntilItIsRepaired() async throws {
        let h = try await Host()
        defer { h.stop() }
        let url = h.remote.host.dir.appendingPathComponent("automation-runs.json")
        let damaged = Data("{".utf8)
        try damaged.write(to: url)
        let client = try await h.remote.typed()
        defer { client.disconnect() }
        // The next run to record is what finds the damage: a run opens, and the file is not written.
        let run = Fixture.agent(in: h.runSpace, name: "watch CI", status: .working)
        var started = h.automation
        started.agentID = run.agent.id
        try await h.remote.server.putState(ShepherdState(spaces: [h.runSpace], tabs: [run.tab], agents: [run.agent], automations: [started]))

        let error = await #expect(throws: RemoteHostClientError.self) { try await client.automationRuns(h.automation.id) }
        guard case .rejected(RemoteAutomationRequest.runHistoryDamagedCode, let message)? = error else {
            Issue.record("expected the run history error, got \(String(describing: error))")
            return
        }
        #expect(message.contains(url.path))
        #expect(try Data(contentsOf: url) == damaged)

        try Data(#"{"version":1,"runs":{}}"#.utf8).write(to: url)
        #expect(try await client.automationRuns(h.automation.id) == [])
    }

    /// Damage that arrives while the host runs is reported by the very next read, with no write in between.
    @Test func runsReportsDamageThatJustArrived() async throws {
        let h = try await Host()
        defer { h.stop() }
        let url = h.remote.host.dir.appendingPathComponent("automation-runs.json")
        let client = try await h.remote.typed()
        defer { client.disconnect() }
        #expect(try await client.automationRuns(h.automation.id) == [])
        let damaged = Data("{".utf8)
        try damaged.write(to: url)
        let error = await #expect(throws: RemoteHostClientError.self) { try await client.automationRuns(h.automation.id) }
        guard case .rejected(RemoteAutomationRequest.runHistoryDamagedCode, _)? = error else {
            Issue.record("expected the run history error, got \(String(describing: error))")
            return
        }
        #expect(try Data(contentsOf: url) == damaged)
    }

    @Test func aHandlerFailureReachesTheClient() async throws {
        let h = try await Host()
        defer { h.stop() }
        h.remote.server.onAutomationRequest = { _, respond in respond(.failed(code: "failed", message: "automation no longer exists")) }
        let client = try await h.remote.typed()
        defer { client.disconnect() }

        await #expect(throws: RemoteHostClientError.self) { try await client.automation(h.automation.id, request: .run) }
        #expect(client.capabilities.contains(RemoteProtocol.automationsCapability))
    }

    // MARK: - Runs

    /// A run opens when its automation gains an agent, follows that agent's status, and closes
    /// when the agent goes; its agent is offered only while it exists.
    @Test func runsFollowTheAutomationsAgent() async throws {
        let h = try await Host()
        defer { h.stop() }
        let server = h.remote.server
        let client = try await h.remote.typed()
        defer { client.disconnect() }
        let first = Fixture.agent(in: h.runSpace, name: "watch CI", status: .working)
        var automation = h.automation
        automation.agentID = first.agent.id
        try await server.putState(ShepherdState(spaces: [h.runSpace], tabs: [first.tab], agents: [first.agent],
                                                automations: [automation]))

        var runs = try await client.automationRuns(automation.id)
        #expect(runs.map(\.result) == [.running] && runs.map(\.agentID) == [first.agent.id])

        let ext = try ExtensionClient(path: h.remote.host.socketPath)
        for (status, result) in [(AgentStatus.blocked, AutomationRunResult.needsYou), (.done, .finished)] {
            try ext.send(.setAgentStatus(agentID: first.agent.id, status: status))
            try await eventually("the run to read \(result)") { await server.automationRuns(automation.id).last?.result == result }
        }
        try await server.deleteAgent(first.agent.id)

        runs = try await client.automationRuns(automation.id)
        let ended = try #require(runs.first)
        #expect(runs.count == 1)
        #expect(ended.result == .finished && ended.agentID == nil)
        #expect(ended.settledAt != nil && ended.endedAt != nil)

        // A second run, stopped mid-turn.
        let second = Fixture.agent(in: h.runSpace, name: "watch CI", status: .working)
        automation.agentID = second.agent.id
        try await server.putState(ShepherdState(spaces: [h.runSpace], tabs: [second.tab], agents: [second.agent],
                                                automations: [automation]))
        try await server.deleteAgent(second.agent.id)
        #expect(try await client.automationRuns(automation.id).map(\.result) == [.finished, .stopped])
    }

    /// The runs outlive the host's launch; one still going when it quit reads as interrupted.
    @Test func runsSurviveARestartAndAnOpenOneReadsInterrupted() async throws {
        let first = try ScratchServer()
        let runSpace = Space(name: "Automations", path: "~", hidden: true)
        let run = Fixture.agent(in: runSpace, name: "watch CI", status: .working)
        var automation = Automation(name: "watch CI", prompt: "watch", cwd: first.dir.path, enabled: true)
        automation.agentID = run.agent.id
        try await first.server.putState(ShepherdState(spaces: [runSpace], tabs: [run.tab], agents: [run.agent],
                                                      automations: [automation]))
        #expect(await first.server.automationRuns(automation.id).map(\.result) == [.running])
        first.stop(keepFiles: true)

        let second = try ScratchServer(dir: first.dir)
        defer { second.stop() }
        let runs = await second.server.automationRuns(automation.id)
        #expect(runs.map(\.result) == [.interrupted])
        #expect(runs.first?.endedAt != nil && runs.first?.agentID == nil)
    }

    @Test func removingAnAutomationForgetsItsRuns() async throws {
        let h = try await Host()
        defer { h.stop() }
        let server = h.remote.server
        let run = Fixture.agent(in: h.runSpace, name: "watch CI", status: .done)
        var automation = h.automation
        automation.agentID = run.agent.id
        try await server.putState(ShepherdState(spaces: [h.runSpace], tabs: [run.tab], agents: [run.agent], automations: [automation]))
        #expect(await server.automationRuns(automation.id).count == 1)

        try await server.removeAutomation(automation.id)
        #expect(await server.automationRuns(automation.id).isEmpty)
    }

    // MARK: - Loops

    /// Automations served with no app, as a headless host does.
    private func serveHeadless(_ remote: RemoteHost) async {
        await MainActor.run {
            let hosting = remote.server.headlessAutomationHosting(launch: { AgentLaunchSettings() }, defaults: {
                AutomationHosting.Defaults(model: "stub/model-a", thinking: .medium, serviceTier: .standard,
                                           worktreeFetchBeforeCreate: false, projectsEnabled: false)
            })
            remote.server.serveAutomations(hosting)
        }
    }

    /// Loops are on with no switch: a Goal loop is saved from any client, the experiment's switch is
    /// no longer offered, and an edit from a client that knows nothing of loops (no `loop`, no
    /// settings) keeps the host's definition; the journal and inbox requests change the loop's own
    /// files, which go when the loop does.
    @Test func aLoopIsSavedWithNoSwitchAndSurvivesAnOlderClientsEdit() async throws {
        let remote = try RemoteHost()
        defer { remote.stop() }
        await serveHeadless(remote)
        let client = try await remote.typed()
        defer { client.disconnect() }
        #expect(client.capabilities.contains(RemoteProtocol.loopsCapability))
        #expect(!client.capabilities.contains(RemoteProtocol.loopsExperimentCapability), "no switch is offered")
        func code(_ body: () async throws -> Void) async -> String? {
            do { try await body(); return nil } catch RemoteHostClientError.rejected(let code, _) { return code } catch { return "\(error)" }
        }
        let id = AutomationID()
        let folder = remote.host.dir.path
        let spec = LoopSpec(goal: "p95 under 300 ms", metric: LoopMetricSpec(source: .command("scripts/bench.sh"), unit: "ms", target: 300))
        let draft = RemoteAutomationDraft(name: "Checkout latency", prompt: "Make checkout fast", cwd: folder, enabled: true, loop: spec)

        try await client.automation(id, request: .create(draft: draft))
        #expect(remote.server.state.automations.first?.loop == spec)
        #expect(remote.server.state.automations.first?.agentID == nil, "saving a goal loop starts nothing")

        // An older client's edit, and the editor's edit that carries the saved loop unchanged, both keep it.
        try await client.automation(id, request: .update(draft: RemoteAutomationDraft(
            name: "Checkout p95", prompt: "Make checkout fast", cwd: folder, enabled: true)))
        let edited = try #require(remote.server.state.automations.first)
        #expect(edited.name == "Checkout p95" && edited.loop == spec)
        try await client.automation(id, request: .update(draft: RemoteAutomationDraft(
            name: "Checkout p95", prompt: "Make checkout fast", cwd: folder, enabled: true,
            settings: AutomationSettings(limits: AutomationLimits(maxConcurrent: 1, maxPerDay: 4)))))
        #expect(remote.server.state.automations.first?.limits.maxPerDay == 4)
        #expect(remote.server.state.automations.first?.loop == spec, "settings without a loop keep the saved one")
        try await client.automation(id, request: .update(draft: RemoteAutomationDraft(
            name: "Checkout p95", prompt: "Make checkout fast", cwd: folder, enabled: false, settings: AutomationSettings(of: edited))))
        #expect(remote.server.state.automations.first?.loop == spec && remote.server.state.automations.first?.enabled == false)
        var changed = spec
        changed.goal = "p95 under 250 ms"
        try await client.automation(id, request: .update(draft: RemoteAutomationDraft(
            name: "Checkout p95", prompt: "Make checkout fast", cwd: folder, enabled: true, loop: changed)))
        #expect(remote.server.state.automations.first?.loop == changed, "a changed loop is saved")

        // Its journal and inbox.
        try await client.automation(id, request: .addNote(text: "Don't touch the payment SDK until Q1"))
        guard case .journal(let page) = try await client.automation(id, request: .journal(before: nil, limit: 20, kind: nil)) else {
            Issue.record("expected a journal page"); return
        }
        let note = try #require(page.entries.first)
        #expect(page.entries.count == 1 && note.kind == .note && note.text == "Don't touch the payment SDK until Q1")
        try await client.automation(id, request: .pinEntry(id: note.id, pinned: true))
        guard case .journal(let pinned) = try await client.automation(id, request: .journal(before: nil, limit: 20, kind: .note)) else {
            Issue.record("expected a journal page"); return
        }
        #expect(pinned.entries.first?.pinned == true)
        try await client.automation(id, request: .deleteEntry(id: note.id))
        #expect(await code { try await client.automation(id, request: .deleteEntry(id: note.id)) } == "no_such_entry")
        try await client.automation(id, request: .addSignal(name: "sentry", text: "TypeError at checkout.ts:41"))
        let loopFolder = remote.server.supportDirectory.appendingPathComponent("loops/\(id.rawValue)")
        try await eventually("the signal in the inbox") { @Sendable in
            ((try? FileManager.default.contentsOfDirectory(atPath: loopFolder.appendingPathComponent("inbox").path)) ?? []).count == 1
        }

        // Reads, and a control on a cycle that doesn't exist.
        #expect(try await client.automation(id, request: .cycles(limit: 10)) == .cycles([]))
        #expect(try await client.automation(id, request: .readings(since: nil)) == .readings([]))
        guard case .digest = try await client.automation(id, request: .digest(day: "2026-12-07")) else { Issue.record("expected a digest"); return }
        #expect(await code { try await client.automation(id, request: .pick(cycleID: UUID(), revision: 1, optionID: "o", text: nil)) } == "no_such_cycle")
        // Read now records a reading: this host reads no metric, so it is a gap with its reason.
        guard case .readings(let read) = try await client.automation(id, request: .readNow) else { Issue.record("expected a reading"); return }
        #expect(read.count == 1 && read.first?.value == nil && read.first?.failure != nil)

        // A Run loop keeps no journal.
        let run = AutomationID()
        try await client.automation(run, request: .create(draft: RemoteAutomationDraft(name: "watch CI", prompt: "Watch CI", cwd: folder, enabled: false)))
        #expect(await code { try await client.automation(run, request: .addNote(text: "n")) } == "not_a_loop")

        // Deleting the loop removes its files.
        try await client.automation(id, request: .delete)
        try await eventually("the loop's folder to go") { @Sendable in !FileManager.default.fileExists(atPath: loopFolder.path) }
    }

    /// A cycle control acts only on the revision it names, and Pick only on a cycle that waits for one.
    @Test func cycleControlsAreFencedByTheCyclesRevision() async throws {
        let remote = try RemoteHost()
        defer { remote.stop() }
        var loop = Automation(name: "Checkout latency", prompt: "p", cwd: remote.host.dir.path)
        loop.loop = LoopSpec(goal: "g", metric: LoopMetricSpec(source: .command("x"), target: 1))
        try await remote.host.seed(ShepherdState(automations: [loop]))
        let cycle = LoopCycle(number: 3, revision: 5, startedAt: 1, phase: .building)
        try await remote.server.enqueue { try remote.server.loopStore.saveCycle(loop.id, cycle) }
        let raw = try await remote.raw()

        try raw.send(.automation(id: 1, automationID: loop.id, request: .cycle(id: cycle.id)))
        #expect(try await raw.next() == .automationResult(id: 1, result: .cycle(cycle)))
        try raw.send(.automation(id: 2, automationID: loop.id, request: .pick(cycleID: cycle.id, revision: 4, optionID: "o", text: nil)))
        guard case .error(2, RemoteAutomationRequest.staleRevisionCode, _) = try await raw.next() else { Issue.record("expected stale_revision"); return }
        try raw.send(.automation(id: 3, automationID: loop.id, request: .pick(cycleID: cycle.id, revision: 5, optionID: "o", text: nil)))
        guard case .error(3, RemoteAutomationRequest.notPickingCode, _) = try await raw.next() else { Issue.record("expected not_picking"); return }
    }

    /// Project loops are Run loops in v1: a Project draft that carries a loop is refused.
    @Test func aProjectDraftWithALoopIsRefused() throws {
        var automation = Automation(name: "n", prompt: "p", cwd: "/r", projectID: ProjectID())
        let draft = RemoteAutomationDraft(name: "n", prompt: "p", cwd: "/r", enabled: true, loop: LoopSpec(goal: "g"))
        let error = #expect(throws: LogicalProjectsError.self) { try SessionServer.applyDraftSettings(draft, to: &automation) }
        #expect(error?.code == "project_scope")
        #expect(automation.loop == nil)
    }

    /// A loop's change reaches a remote client that reads it (it lists `loopsCapability`) as a
    /// hint naming the loop, so a phone's Loops and sidebar show a waiting Pick without polling. A
    /// client that doesn't list it is sent nothing.
    @Test func aLoopsChangeReachesTheRemoteClientsThatReadIt() async throws {
        let remote = try RemoteHost()
        defer { remote.stop() }
        await serveHeadless(remote)
        let reader = try await remote.typed()
        defer { reader.disconnect() }
        let older = try await remote.typed(capabilities: RemoteProtocol.clientCapabilities.filter { $0 != RemoteProtocol.loopsCapability })
        defer { older.disconnect() }
        let heard = Locked<[AutomationID?]>([]), olderHeard = Locked<[AutomationID?]>([])
        await MainActor.run {
            reader.onAutomationsChanged = { id, _ in heard.withValue { $0.append(id) } }
            older.onAutomationsChanged = { id, _ in olderHeard.withValue { $0.append(id) } }
        }
        let id = AutomationID()
        let spec = LoopSpec(goal: "p95 under 300 ms", metric: LoopMetricSpec(source: .command("scripts/bench.sh"), unit: "ms", target: 300))
        try await reader.automation(id, request: .create(draft: RemoteAutomationDraft(
            name: "Checkout latency", prompt: "Make checkout fast", cwd: remote.host.dir.path, enabled: true, loop: spec)))
        try await reader.automation(id, request: .addNote(text: "Don't touch the payment SDK until Q1"))
        try await eventually("the note's change reaches the reader") { @Sendable in heard.current.contains(id) }
        // The older client's connection is still served (a read answers) but was sent no push.
        #expect(try await older.automation(id, request: .cycles(limit: 1)) == .cycles([]))
        #expect(olderHeard.current.isEmpty)
    }
}
