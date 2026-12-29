import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

/// Automations served by `SessionServer` with no app (`headlessAutomationHosting`): an enabled
/// automation's run starts at launch, Stop deletes it, the `automation_*` requests are answered,
/// and a triggered run starts its thread on a worktree. `startNewAgent` is the start under all of them.
@Suite("Automations hosted by the server", .mainActorExclusive)
@MainActor
struct AutomationHostingTests {
    /// The iPhone and iPad Automations screens' requests (`RemoteHostClient.automation`), served
    /// with no app: create, run, read its runs, stop, turn off, delete.
    @Test func aRemoteClientManagesAutomationsWithoutTheApp() async throws {
        try StubPi.installAsEngine()
        let remote = try RemoteHost()
        defer { remote.stop() }
        serve(remote.host)
        let client = try await remote.typed()
        defer { client.disconnect() }
        let id = AutomationID()
        let draft = RemoteAutomationDraft(name: "watch CI", prompt: "Watch CI", cwd: remote.host.dir.path, enabled: true)
        try await client.automation(id, request: .create(draft: draft))
        try await client.automation(id, request: .run)
        let run = try #require(remote.server.state.automations.first?.agentID)
        try await eventually("the run in its log") { @Sendable in (try? await client.automationRuns(id))?.first?.agentID == run }
        try await client.automation(id, request: .stop)
        try await eventuallyOnMain("the run to stop") { !remote.server.state.agents.contains { $0.id == run } }
        try await client.automation(id, request: .setEnabled(enabled: false))
        #expect(remote.server.state.automations.first?.enabled == false)
        try await client.automation(id, request: .delete)
        #expect(remote.server.state.automations.isEmpty)
    }

    @Test func reviewedRunRejectsUnseenHostChangesAndNeverReplays() async throws {
        try StubPi.installAsEngine()
        let remote = try RemoteHost()
        defer { remote.stop() }
        let server = remote.server
        serve(remote.host)
        let client = try await remote.typed()
        defer { client.disconnect() }
        let automation = Automation(name: "Review", prompt: "tools:0 reviewed", cwd: remote.host.dir.path)
        try await server.addAutomation(automation)
        func decision() async throws -> RemoteAutomationRequest {
            let history = try await client.automationRuns(automation.id)
            return try #require(AutomationDeliveryReview(key: .init(host: UUID(), automation: automation.id),
                                                        request: .run, automation: automation, runs: history, record: nil)).guardedRequest
        }
        func changeHostOnly() async throws {
            try await server.enqueue { @Sendable in
                server.runLog.recordFailure(automation.id, trigger: nil, triggerURL: nil, message: "Unknown",
                                            startup: .init(phase: .failed, delivery: .uncertain))
            }
        }
        let clear = try await decision()
        try await changeHostOnly()
        let confirmed = try await decision()
        try await changeHostOnly()
        for stale in [clear, confirmed, RemoteAutomationRequest.run] {
            do {
                try await client.automation(automation.id, request: stale)
                Issue.record("A stale or unguarded run was accepted")
            } catch RemoteHostClientError.rejected(let code, _) {
                #expect(code == RemoteAutomationRequest.staleRevisionCode)
            }
        }
        #expect(server.state.agents.isEmpty)
        #expect(await server.automationRuns(automation.id).count == 2)
        let current = try await decision()
        try await client.automation(automation.id, request: current)
        #expect(server.state.agents.count == 1)
        await #expect(throws: RemoteHostClientError.self) {
            try await client.automation(automation.id, request: current)
        }
        #expect(server.state.agents.count == 1)
    }

    @Test(arguments: [false, true])
    func reviewedRunChecksAgainAtOpeningDispatch(changed: Bool) async throws {
        try StubPi.installAsEngine()
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let server = h.server
        let gate = h.dir.appendingPathComponent("release"), log = h.dir.appendingPathComponent("stdin.jsonl")
        defer { try? Data().write(to: gate) }
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_GATE": gate.path, "STUB_PI_LOG": log.path]
        server.serveAutomations(server.headlessAutomationHosting(launch: { [launch] in launch }, defaults: { .stub }))
        let automation = Automation(name: "Review", prompt: "tools:0 reviewed once", cwd: h.dir.path)
        try await server.addAutomation(automation)
        let scope = try #require(AutomationDeliveryScope(request: .run, automation: automation, runs: [], cycles: []))
        try await server.startAutomation(automation.id, scope: scope)
        let agent = try #require(server.state.automations.first?.agentID)
        if changed {
            try await server.enqueue { @Sendable in
                server.runLog.recordFailure(automation.id, trigger: nil, triggerURL: nil, message: "Late failure",
                                            startup: .init(phase: .failed, delivery: .uncertain))
            }
        }
        try Data().write(to: gate)
        try await eventually("the original receipt to settle") { @Sendable in
            let run = await server.automationRuns(automation.id).first { $0.agentID == agent }
            return changed ? run?.failure == AutomationDeliveryReview.changed : run?.startup?.delivery == .confirmed
        }
        // The stub also logs a service-tier observation containing the
        // message. Count actual RPC prompts, never that observation.
        let records = try Data(contentsOf: log).split(separator: UInt8(ascii: "\n"))
        let prompts = try records.compactMap { line -> String? in
            let record = try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any]
            return record?["type"] as? String == "prompt" ? record?["message"] as? String : nil
        }
        #expect(prompts.filter { $0.contains("reviewed once") }.count == (changed ? 0 : 1))
    }

    @Test func reviewedRunRechecksAfterProvisioning() async throws {
        try StubPi.installAsEngine()
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        serve(h)
        let server = h.server
        let automation = Automation(name: "Review", prompt: "do not send", cwd: h.dir.path)
        try await server.addAutomation(automation)
        var hosting = try #require(server.automationHosting)
        hosting.startAgent = { config in
            try await server.startNewAgentWithReceipt(config, launch: .init(), defaultServiceTier: .standard, prepare: { _ in
                try await server.enqueue { @Sendable in
                    server.runLog.recordFailure(automation.id, trigger: nil, triggerURL: nil, message: "Unknown",
                                                startup: .init(phase: .failed, delivery: .uncertain))
                }
            })
        }
        server.automationHosting = hosting
        let scope = try #require(AutomationDeliveryScope(request: .run, automation: automation, runs: [], cycles: []))
        let refusal = await #expect(throws: AgentStartFailure.self) {
            try await server.startAutomation(automation.id, scope: scope)
        }
        #expect(refusal?.message == AutomationDeliveryReview.changed)
        #expect(server.state.agents.isEmpty)
        #expect(await server.automationRuns(automation.id).count == 1)
    }

    private func serve(_ h: ScratchServer) {
        // The host's MCP, as `ShepherdHost` resolves it from the app's servers and Keychain.
        let mcp: AgentSpawn.MCP = { _, _, _, _, _ in MCPLaunch(extensions: MCPLaunch.builtIns, environment: ["MCP_SECRET": "acme-token"]) }
        let hosting = h.server.headlessAutomationHosting(launch: { AgentLaunchSettings() }, mcp: mcp, defaults: {
            AutomationHosting.Defaults(model: "stub/model-a", thinking: .medium, serviceTier: .standard,
                                       worktreeFetchBeforeCreate: false, projectsEnabled: false)
        })
        h.server.serveAutomations(hosting)
    }

    private func paneSession(_ agent: Agent, on h: ScratchServer) -> SessionID? {
        h.server.state.tabs.first { $0.id == agent.tabID }?.layout.leaf(withID: agent.paneID!)?.sessionID
    }

    private func launch(of id: AgentID) -> StubPi.Launch? {
        StubPi.launches().last { $0.env["SHEPHERD_AGENT_ID"] == id.rawValue }
    }

    @Test func aNewAgentStartsBoundToItsPane() async throws {
        try StubPi.installAsEngine()
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let space = Space(name: "acme-web", path: h.dir.path)
        try await h.server.addSpace(space)
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: h.dir.path, model: "stub/model-a", thinking: .low,
                                    initialPrompt: "Check the build")
        let id = try await h.server.startNewAgent(config, launch: AgentLaunchSettings(), defaultServiceTier: .standard)
        let agent = try #require(h.server.state.agents.first { $0.id == id })
        #expect(agent.spaceID == space.id && agent.name == "Check the build")
        let session = try #require(paneSession(agent, on: h))
        #expect(await h.server.sessionInfo(sessionID: session)?.isAlive == true)
        try await eventuallyOnMain("the stub to record the launch") { launch(of: id) != nil }
    }

    @Test func handledCommandSettlesWithoutAModelTurn() async throws {
        try StubPi.installAsEngine()
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let automation = Automation(name: "Rename", prompt: "/session-name info done", cwd: h.dir.path)
        try await h.server.addAutomation(automation)
        serve(h)
        try await h.server.startAutomation(automation.id)
        try await eventually("receipt confirms a command, not a model turn") { @Sendable in
            let run = await h.server.automationRuns(automation.id).last
            return run?.startup?.phase == .handled && run?.startup?.delivery == .confirmed && run?.result == .finished
        }
    }

    @Test func refusedOpeningClosesOnlyItsOwnRun() async throws {
        try StubPi.installAsEngine()
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let automation = Automation(name: "watch CI", prompt: "refuse", cwd: h.dir.path, model: "stub/model-b")
        try await h.server.addAutomation(automation)
        serve(h)
        try await h.server.startAutomation(automation.id)
        let agent = try #require(h.server.state.automations.first?.agentID)
        try await eventually("the refused opening to end the linked run") { @Sendable in
            await h.server.automationRuns(automation.id).last?.result == .failed
        }
        let runs = await h.server.automationRuns(automation.id)
        #expect(runs.count == 1 && runs.first?.endedAt != nil && runs.first?.unread == true)
        #expect(runs.first?.agentID == agent)
        #expect(runs.first?.startup?.phase == .failed && runs.first?.startup?.delivery == .uncertain)
        #expect(launch(of: agent)?.argv.contains("stub/model-b") == true)
    }

    /// A host whose one enabled automation started its run as the host came up.
    private func startedRun() async throws -> (h: ScratchServer, automation: Automation, agent: Agent) {
        try StubPi.installAsEngine()
        let h = try ScratchServer.fresh()
        let automation = Automation(name: "watch CI", prompt: "Watch CI", cwd: h.dir.path, enabled: true)
        try await h.server.addAutomation(automation)
        serve(h)
        await h.server.autoStartAutomations()
        let run = try #require(h.server.state.automations.first?.agentID)
        return (h, automation, try #require(h.server.state.agents.first { $0.id == run }))
    }

    @Test func anEnabledAutomationRunsAtLaunchAndStopDeletesIt() async throws {
        let (h, automation, agent) = try await startedRun()
        defer { h.stop() }
        let run = agent.id
        #expect(agent.name == "watch CI")
        #expect(h.server.state.spaces.first { $0.id == agent.spaceID }?.holdsAutomations == true)
        #expect(paneSession(agent, on: h) != nil)
        try await eventuallyOnMain("the run's pi to launch") { launch(of: run) != nil }
        #expect(launch(of: run)?.env["SHEPHERD_AUTOMATION"] == "1", "a run can't create automations")
        #expect(launch(of: run)?.env["MCP_SECRET"] == "acme-token", "a run's pi gets the host's MCP")

        try await h.server.stopAutomation(automation.id)
        try await eventuallyOnMain("the run to go") {
            !h.server.state.agents.contains { $0.id == run } && h.server.state.automations.first?.agentID == nil
        }
    }

    /// A launch run that can't start leaves a failed run saying why, and the next automation still starts.
    @Test func aLaunchRunThatCantStartIsRecordedAsFailed() async throws {
        try StubPi.installAsEngine()
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let gone = h.dir.appendingPathComponent("gone").path
        let broken = Automation(name: "watch docs", prompt: "Watch docs", cwd: gone, enabled: true)
        let good = Automation(name: "watch CI", prompt: "Watch CI", cwd: h.dir.path, enabled: true)
        try await h.server.addAutomation(broken)
        try await h.server.addAutomation(good)
        serve(h)
        await h.server.autoStartAutomations()

        let runs = await h.server.automationRuns(broken.id)
        let run = try #require(runs.first)
        #expect(runs.count == 1 && run.result == .failed && run.endedAt != nil && run.unread && run.agentID == nil)
        #expect(run.failure?.contains(gone) == true)
        #expect(run.startup == AutomationStartup(phase: .admissionFailed, delivery: .notSent, recovery: .locateFolder))
        #expect(h.server.state.automations.first { $0.id == broken.id }?.agentID == nil)
        let started = try #require(h.server.state.automations.first { $0.id == good.id }?.agentID)
        #expect(h.server.state.agents.map(\.id) == [started])
    }

    /// An update taken in place restarts nothing, so a run that was stopped stays stopped.
    @Test func anUpdateStartsNoRunAgainThatWasStopped() async throws {
        // In a process of its own: a server frozen for good would hold up the tests beside it.
        await #expect(processExitsWith: .success) {
            await HostHandoffTests.reported { try await AutomationHostingTests.stoppedRunAcrossAHandOver() }
        }
    }

    private static func stoppedRunAcrossAHandOver() async throws {
        try StubPi.installAsEngine()
        let old = try ScratchServer.fresh()
        let automation = Automation(name: "watch CI", prompt: "Watch CI", cwd: old.dir.path, enabled: true)
        try await old.server.addAutomation(automation)
        AutomationHostingTests().serve(old)
        await old.server.autoStartAutomations()
        let run = try #require(old.server.state.automations.first?.agentID)
        try await old.server.stopAutomation(automation.id)
        try await eventuallyOnMain("the run to go") { !old.server.state.agents.contains { $0.id == run } }

        let next = try await HostHandoffTests.handOver(old)
        defer { next.stop() }
        AutomationHostingTests().serve(next)
        await next.server.autoStartAutomations()
        #expect(next.server.state.automations.first?.enabled == true)
        #expect(next.server.state.automations.first?.agentID == nil)
        #expect(next.server.state.agents.isEmpty)
    }

    /// A run whose pi stops on its own ends as failed, with why. Its thread stays and says so, and
    /// the automation is free: Run now replaces the stopped run as it replaces a settled one.
    @Test func aManualRunWhosePiStopsOnItsOwnEndsFailedAndRunNowStartsTheNext() async throws {
        let (h, automation, agent) = try await startedRun()
        defer { h.stop() }
        let run = agent.id
        let session = try #require(paneSession(agent, on: h))
        try await eventually("the run's thread to serve", timeout: .seconds(20)) { @Sendable in await h.server.threadServes(sessionID: session) }
        let reporter = try ExtensionClient(path: h.socketPath)
        defer { reporter.closeConnection() }
        try reporter.send(.setAgentStatus(agentID: run, status: .working))
        try await eventuallyOnMain("the run to work") { h.server.state.agents.first { $0.id == run }?.status == .working }
        await #expect(throws: (any Error).self, "a live run refuses a second") { try await h.server.startAutomation(automation.id) }

        let pid = try await h.server.enqueue { @Sendable in try #require(h.server.rpcThread(forAgent: run)).session.processIdentifier }
        #expect(kill(pid, SIGKILL) == 0)
        try await eventually("the run to end") { @Sendable in await h.server.automationRuns(automation.id).last?.result == .failed }
        let ended = try #require(await h.server.automationRuns(automation.id).last)
        #expect(ended.failure == "The agent stopped unexpectedly (signal 9).")
        #expect(ended.endedAt != nil && ended.unread && ended.agentID == run, "the run keeps its agent, so it opens its thread")
        #expect(h.server.state.agents.contains { $0.id == run } && h.server.state.automations.first?.agentID == run)
        #expect(h.server.state.agents.first { $0.id == run }?.status == .idle)
        let thread = try await h.server.nativeThread(agentID: run, request: .snapshot()).snapshotValue
        #expect(thread?.startProblem?.kind == .stopped && thread?.startProblem?.signal == 9)

        try await h.server.startAutomation(automation.id)
        let next = try #require(h.server.state.automations.first?.agentID)
        #expect(next != run)
        try await eventuallyOnMain("the stopped run's thread to go") { !h.server.state.agents.contains { $0.id == run } }
        let runs = await h.server.automationRuns(automation.id)
        #expect(runs.count == 2 && runs.last?.agentID == next && runs.last?.result == .running)
    }

    @Test func scheduledPauseResumeAfterClaimKeepsResumeAndFreshRunsWork() async throws {
        let t0 = ISO8601DateFormatter().date(from: "2026-10-30T08:00:00Z")!
        try await pauseResumeAfterClaim(
            trigger: .schedule(AutomationSchedule(rrule: "FREQ=HOURLY;BYMINUTE=0")),
            baseline: { h in await h.server.automationTriggers.setTestClock({ t0 }) },
            first: { h in await h.server.automationTriggers.setTestClock({ t0.addingTimeInterval(3_700) }) },
            fresh: { h in await h.server.automationTriggers.setTestClock({ t0.addingTimeInterval(7_300) }) })
    }

    @Test func githubPauseResumeAfterClaimKeepsResumeAndFreshRunsWork() async throws {
        let t0 = ISO8601DateFormatter().date(from: "2026-10-30T08:00:00Z")!
        let firstAt = t0.addingTimeInterval(115)
        let first = GitHubItem(repo: "acme/app", number: 1, isPullRequest: false, title: "Issue 1", body: "please fix",
                               url: "https://github.com/acme/app/issues/1", createdAt: t0,
                               author: "stranger", association: "NONE", labels: ["shepherd"], headOID: nil, updatedAt: firstAt,
                               events: [.init(id: "L1-\(Int(firstAt.timeIntervalSince1970))", at: firstAt,
                                              activity: .labeled(label: "shepherd", actor: "maintainer"))])
        let secondAt = t0.addingTimeInterval(200)
        let second = GitHubItem(repo: "acme/app", number: 2, isPullRequest: false, title: "Issue 2", body: "also fix",
                                url: "https://github.com/acme/app/issues/2", createdAt: t0,
                                author: "stranger", association: "NONE", labels: ["shepherd"], headOID: nil, updatedAt: secondAt,
                                events: [.init(id: "L2-\(Int(secondAt.timeIntervalSince1970))", at: secondAt,
                                               activity: .labeled(label: "shepherd", actor: "maintainer"))])
        let trigger = AutomationTrigger.github([GitHubTrigger(events: [.issueLabeled], labels: ["shepherd"])])
        try await pauseResumeAfterClaim(
            trigger: trigger,
            baseline: { h in
                await h.server.automationTriggers.setTestClock({ t0 })
                await h.server.automationTriggers.setTestSource(.init(activity: { _, _ in [] }, originRepo: { _ in "acme/app" }))
            },
            first: { h in
                await h.server.automationTriggers.setTestClock({ t0.addingTimeInterval(120) })
                await h.server.automationTriggers.setTestSource(.init(activity: { _, _ in [first] }, originRepo: { _ in "acme/app" }))
            },
            fresh: { h in
                await h.server.automationTriggers.setTestClock({ t0.addingTimeInterval(210) })
                await h.server.automationTriggers.setTestSource(.init(activity: { _, _ in [second] }, originRepo: { _ in "acme/app" }))
            })
    }

    @Test func scheduledPauseAllResumeAfterClaimKeepsResumeAndFreshRunsWork() async throws {
        let t0 = ISO8601DateFormatter().date(from: "2026-10-30T08:00:00Z")!
        try await pauseResumeAfterClaim(
            trigger: .schedule(AutomationSchedule(rrule: "FREQ=HOURLY;BYMINUTE=0")),
            baseline: { h in await h.server.automationTriggers.setTestClock({ t0 }) },
            first: { h in await h.server.automationTriggers.setTestClock({ t0.addingTimeInterval(3_700) }) },
            fresh: { h in await h.server.automationTriggers.setTestClock({ t0.addingTimeInterval(7_300) }) },
            pauseAll: true)
    }

    @Test func githubPauseAllResumeAfterClaimKeepsResumeAndFreshRunsWork() async throws {
        let t0 = ISO8601DateFormatter().date(from: "2026-10-30T08:00:00Z")!
        let firstAt = t0.addingTimeInterval(115)
        let first = GitHubItem(repo: "acme/app", number: 1, isPullRequest: false, title: "Issue 1", body: "please fix",
                               url: "https://github.com/acme/app/issues/1", createdAt: t0,
                               author: "stranger", association: "NONE", labels: ["shepherd"], headOID: nil, updatedAt: firstAt,
                               events: [.init(id: "L1-\(Int(firstAt.timeIntervalSince1970))", at: firstAt,
                                              activity: .labeled(label: "shepherd", actor: "maintainer"))])
        let secondAt = t0.addingTimeInterval(200)
        let second = GitHubItem(repo: "acme/app", number: 2, isPullRequest: false, title: "Issue 2", body: "also fix",
                                url: "https://github.com/acme/app/issues/2", createdAt: t0,
                                author: "stranger", association: "NONE", labels: ["shepherd"], headOID: nil, updatedAt: secondAt,
                                events: [.init(id: "L2-\(Int(secondAt.timeIntervalSince1970))", at: secondAt,
                                               activity: .labeled(label: "shepherd", actor: "maintainer"))])
        let trigger = AutomationTrigger.github([GitHubTrigger(events: [.issueLabeled], labels: ["shepherd"])])
        try await pauseResumeAfterClaim(
            trigger: trigger,
            baseline: { h in
                await h.server.automationTriggers.setTestClock({ t0 })
                await h.server.automationTriggers.setTestSource(.init(activity: { _, _ in [] }, originRepo: { _ in "acme/app" }))
            },
            first: { h in
                await h.server.automationTriggers.setTestClock({ t0.addingTimeInterval(120) })
                await h.server.automationTriggers.setTestSource(.init(activity: { _, _ in [first] }, originRepo: { _ in "acme/app" }))
            },
            fresh: { h in
                await h.server.automationTriggers.setTestClock({ t0.addingTimeInterval(210) })
                await h.server.automationTriggers.setTestSource(.init(activity: { _, _ in [second] }, originRepo: { _ in "acme/app" }))
            },
            pauseAll: true)
    }

    private func pauseResumeAfterClaim(trigger: AutomationTrigger,
                                       baseline: (ScratchServer) async -> Void,
                                       first: (ScratchServer) async -> Void,
                                       fresh: (ScratchServer) async -> Void,
                                       pauseAll: Bool = false) async throws {
        try StubPi.installAsEngine()
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let good = Automation(name: "fresh", prompt: "tools:0 fresh", cwd: h.dir.path, trigger: trigger, workspace: .local)
        let gone = h.dir.appendingPathComponent("gone").path
        let failing = Automation(name: "failure", prompt: "tools:0 fail", cwd: gone, trigger: trigger, workspace: .local)
        try await h.server.addAutomation(good)
        try await h.server.addAutomation(failing)
        serve(h)
        await baseline(h)
        await h.server.automationTriggers.tick()

        var reaches = 0
        var release: CheckedContinuation<Void, Never>?
        h.server.triggeredStartGate = {
            reaches += 1
            guard reaches == 1 else { return }
            await withCheckedContinuation { release = $0 }
        }
        await first(h)
        let claimed = Task { await h.server.automationTriggers.tick() }
        try await eventuallyOnMain("a claimed start to reach the gate") { release != nil }
        if pauseAll {
            try await h.server.automationTriggers.setAllPaused(true)
            try await h.server.automationTriggers.setAllPaused(false)
        } else {
            for automation in [good, failing] {
                try await h.server.pauseAutomationTriggers(automation.id)
                try await h.server.automationTriggers.resume(automation.id)
            }
        }
        release?.resume()
        release = nil
        await claimed.value
        h.server.triggeredStartGate = nil

        #expect((await h.server.automationTriggers.status(of: good)).state == .active)
        #expect((await h.server.automationTriggers.status(of: failing)).state == .active)
        let goodRuns = await h.server.automationRuns(good.id)
        let failingRuns = await h.server.automationRuns(failing.id)
        #expect(goodRuns.isEmpty && failingRuns.isEmpty)
        #expect(h.server.state.agents.isEmpty, "a refusal from the stale claim starts nothing")
        await h.server.automationTriggers.tick()
        let replayedGoodRuns = await h.server.automationRuns(good.id)
        let replayedFailingRuns = await h.server.automationRuns(failing.id)
        #expect(replayedGoodRuns.isEmpty && replayedFailingRuns.isEmpty, "the claimed event is not replayed")

        await fresh(h)
        await h.server.automationTriggers.tick()
        try await eventuallyOnMain("the fresh valid event to start") {
            h.server.state.agents.contains { $0.automationOrigin?.automationID == good.id }
        }
        try await eventually("the current genuine launch failure to pause") { @Sendable in
            await h.server.automationTriggers.status(of: failing).state == .paused
        }
        #expect((await h.server.automationTriggers.status(of: good)).state == .active)
        let failure = try #require(await h.server.automationRuns(failing.id).last)
        #expect(failure.result == .failed && failure.failure?.contains(gone) == true)
    }

    @Test func stopAfterReviewedClaimWhileAlreadyPausedFencesLaunchAndKeepsReviewedControls() async throws {
        try StubPi.installAsEngine()
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let log = h.dir.appendingPathComponent("reviewed-paused-prompts.jsonl")
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_LOG": log.path]
        h.server.serveAutomations(h.server.headlessAutomationHosting(launch: { [launch] in launch }, defaults: { .stub }))

        let t0 = ISO8601DateFormatter().date(from: "2026-10-30T08:00:00Z")!
        func item(_ number: Int, at date: Date) -> GitHubItem {
            GitHubItem(repo: "acme/app", number: number, isPullRequest: false, title: "Issue \(number)", body: "please fix",
                       url: "https://github.com/acme/app/issues/\(number)", createdAt: t0,
                       author: "stranger", association: "NONE", labels: ["shepherd"], headOID: nil, updatedAt: date,
                       events: [.init(id: "L\(number)-\(Int(date.timeIntervalSince1970))", at: date,
                                      activity: .labeled(label: "shepherd", actor: "maintainer"))])
        }
        let first = item(1, at: t0.addingTimeInterval(115))
        let second = item(2, at: t0.addingTimeInterval(200))
        let stopped = item(3, at: t0.addingTimeInterval(205))
        let fresh = item(4, at: t0.addingTimeInterval(280))
        let trigger = AutomationTrigger.github([GitHubTrigger(events: [.issueLabeled], labels: ["shepherd"])])
        let automation = Automation(name: "Review while paused", prompt: "tools:0 reviewed", cwd: h.dir.path,
                                    trigger: trigger, workspace: .local,
                                    limits: AutomationLimits(maxConcurrent: 0, maxPerDay: 1))
        try await h.server.addAutomation(automation)
        await h.server.automationTriggers.setTestClock({ t0 })
        await h.server.automationTriggers.setTestSource(.init(activity: { _, _ in [] }, originRepo: { _ in "acme/app" }))
        await h.server.automationTriggers.tick()
        await h.server.automationTriggers.setTestClock({ t0.addingTimeInterval(120) })
        await h.server.automationTriggers.setTestSource(.init(activity: { _, _ in [first] }, originRepo: { _ in "acme/app" }))
        await h.server.automationTriggers.tick()
        try await eventuallyOnMain("the first triggered run to start") {
            h.server.state.agents.contains { $0.automationOrigin?.automationID == automation.id }
        }

        await h.server.automationTriggers.setTestClock({ t0.addingTimeInterval(210) })
        await h.server.automationTriggers.setTestSource(.init(activity: { _, _ in [first, second, stopped] }, originRepo: { _ in "acme/app" }))
        await h.server.automationTriggers.tick()
        let queued = (await h.server.automationTriggers.status(of: automation)).pending
        #expect(queued.compactMap { $0.number } == [2, 3], "the daily limit leaves both events for reviewed Run")
        try await h.server.pauseAutomationTriggers(automation.id)

        func scope(for event: AutomationEvent) async throws -> AutomationDeliveryScope {
            let runs = await h.server.automationRuns(automation.id)
            return try #require(AutomationDeliveryScope(request: .runEvent(eventID: event.id),
                                                        automation: automation, runs: runs, cycles: []))
        }
        let allowed = try #require(queued.first)
        let allowedScope = try await scope(for: allowed)
        try await h.server.automationTriggers.runPending(automation, eventID: allowed.id, scope: allowedScope)
        try await eventually("the reviewed prompt to reach stub pi") { @Sendable in
            (try? Data(contentsOf: log)).map { String(decoding: $0, as: UTF8.self).contains("Issue 2") } == true
        }
        #expect((await h.server.automationTriggers.status(of: automation)).state == .paused,
                "an explicit reviewed Run remains allowed while paused")

        let staleEvent = try #require(queued.last)
        let staleScope = try await scope(for: staleEvent)
        let agentsBeforeStop = Set(h.server.state.agents.filter { $0.automationOrigin?.automationID == automation.id }.map(\.id))
        let promptLogBeforeStop = try Data(contentsOf: log)
        var release: CheckedContinuation<Void, Never>?
        h.server.triggeredStartGate = { await withCheckedContinuation { release = $0 } }
        let staleStart = Task {
            try await h.server.automationTriggers.runPending(automation, eventID: staleEvent.id, scope: staleScope)
        }
        try await eventuallyOnMain("the reviewed claim made while paused to reach launch") { release != nil }
        try await h.server.stopAutomation(automation.id)
        release?.resume()
        release = nil
        do {
            try await staleStart.value
            Issue.record("Stop must invalidate a reviewed claim when its automation was already paused")
        } catch let failure as AgentStartFailure {
            #expect(failure.message.localizedCaseInsensitiveContains("stopped"))
        }
        h.server.triggeredStartGate = nil
        #expect(Set(h.server.state.agents.filter { $0.automationOrigin?.automationID == automation.id }.map(\.id))
                == agentsBeforeStop, "the stopped claim starts no thread")
        #expect(try Data(contentsOf: log) == promptLogBeforeStop, "the stopped claim sends no prompt")
        #expect((await h.server.automationTriggers.status(of: automation)).pending.allSatisfy { $0.id != staleEvent.id },
                "the stopped claim is not replayed")

        try await h.server.automationTriggers.resume(automation.id)
        await h.server.automationTriggers.tick()
        await h.server.automationTriggers.setTestClock({ t0.addingTimeInterval(300) })
        await h.server.automationTriggers.setTestSource(.init(activity: { _, _ in [first, second, stopped, fresh] }, originRepo: { _ in "acme/app" }))
        await h.server.automationTriggers.tick()
        let freshEvent = try #require((await h.server.automationTriggers.status(of: automation)).pending.first)
        #expect(freshEvent.number == 4, "Resume does not replay the stopped event")
        let freshScope = try await scope(for: freshEvent)
        try await h.server.automationTriggers.runPending(automation, eventID: freshEvent.id, scope: freshScope)
        try await eventually("the fresh reviewed prompt to reach stub pi") { @Sendable in
            (try? Data(contentsOf: log)).map { String(decoding: $0, as: UTF8.self).contains("Issue 4") } == true
        }
    }

    @Test(arguments: [false, true])
    func stopAfterScheduledClaimBeforeRunFenceCaptureRefusesDestination(existingThread: Bool) async throws {
        try StubPi.installAsEngine()
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let existing: PiAgent?
        if existingThread { existing = try await PiAgent.launch(on: h) } else { existing = nil }
        if let existing { _ = try await existing.ready() }
        let t0 = ISO8601DateFormatter().date(from: "2026-10-30T08:00:00Z")!
        var automation = Automation(name: "claimed run", prompt: "tools:0 claimed", cwd: h.dir.path,
                                    trigger: .schedule(AutomationSchedule(rrule: "FREQ=HOURLY;BYMINUTE=0")),
                                    workspace: .local)
        if let existing { automation.destination = .thread(existing.agent.id) }
        try await h.server.addAutomation(automation)
        serve(h)
        await h.server.automationTriggers.setTestClock({ t0 })
        await h.server.automationTriggers.tick()
        await h.server.automationTriggers.setTestClock({ t0.addingTimeInterval(3_700) })
        var release: CheckedContinuation<Void, Never>?
        h.server.triggeredStartGate = {
            await withCheckedContinuation { release = $0 }
        }
        let tick = Task { await h.server.automationTriggers.tick() }
        try await eventuallyOnMain("the scheduled claim to reach the Run gate") { release != nil }
        try await h.server.stopAutomation(automation.id)
        release?.resume()
        release = nil
        await tick.value
        h.server.triggeredStartGate = nil

        #expect(await h.server.automationRuns(automation.id).isEmpty)
        if let existing {
            #expect(h.server.state.agents.map(\.id) == [existing.agent.id], "Stop cannot start or replace the existing thread")
        } else {
            #expect(h.server.state.agents.isEmpty, "Stop cannot create a new thread")
        }
        await h.server.automationTriggers.tick()
        #expect(await h.server.automationRuns(automation.id).isEmpty, "the stopped claim never replays")
    }

    /// Without `SHEPHERD_AUTOMATION` a Muse, Codex or Antigravity run would start again with full access.
    @Test func aScheduledRunWhoseEngineStartsAgainIsStillUnattended() async throws {
        let (h, _, agent) = try await startedRun()
        defer { h.stop() }
        let run = agent.id
        let session = try #require(paneSession(agent, on: h))
        try await eventually("the run's thread to serve", timeout: .seconds(20)) { @Sendable in await h.server.threadServes(sessionID: session) }
        let pid = try await h.server.enqueue { @Sendable in try #require(h.server.rpcThread(forAgent: run)).session.processIdentifier }
        #expect(kill(pid, SIGKILL) == 0)
        try await eventually("the engine to stop") { @Sendable in await h.server.sessionInfo(sessionID: session)?.isAlive != true }

        let cwd = h.dir.path
        _ = try await h.server.respawnAgent(AgentSpawn(agent: agent, cwd: cwd, settings: AgentLaunchSettings()))
        try await eventuallyOnMain("the run's engine to launch again") {
            StubPi.launches().filter { $0.env["SHEPHERD_AGENT_ID"] == run.rawValue }.count == 2
        }
        #expect(launch(of: run)?.env["SHEPHERD_AUTOMATION"] == "1")
    }

    /// With the run history unreadable no run can be recorded, and the live count that gates the next
    /// one comes from it: launch, Run now and a triggered run all refuse, and the file stays as it was.
    @Test func aDamagedRunHistoryStartsNothingUntilItIsRepaired() async throws {
        try StubPi.installAsEngine()
        let dir = try makeScratchDirectory("srv")
        let url = dir.appendingPathComponent("automation-runs.json")
        let damaged = Data("{".utf8)
        try damaged.write(to: url)
        let h = try ScratchServer(dir: dir)
        defer { h.stop() }
        let manual = Automation(name: "watch CI", prompt: "Watch CI", cwd: h.dir.path, enabled: true)
        let triggered = Automation(name: "issue loop", prompt: "Implement it.", cwd: h.dir.path,
                                   trigger: .schedule(AutomationSchedule(rrule: "FREQ=DAILY")))
        try await h.server.addAutomation(manual)
        try await h.server.addAutomation(triggered)
        serve(h)

        await h.server.autoStartAutomations()
        #expect(h.server.state.automations.compactMap(\.agentID).isEmpty)
        for id in [manual.id, triggered.id] {
            let error = await #expect(throws: AgentStartFailure.self) { try await h.server.startAutomation(id) }
            #expect(error?.message.contains(url.path) == true)
        }
        await #expect(throws: AgentStartFailure.self) { try await h.server.startTriggeredRun(triggered, events: []) }
        #expect(h.server.state.agents.isEmpty)
        #expect(try Data(contentsOf: url) == damaged)

        try Data(#"{"version":1,"runs":{}}"#.utf8).write(to: url)
        try await h.server.startAutomation(manual.id)
        #expect(h.server.state.automations.first { $0.id == manual.id }?.agentID != nil)
    }

    @Test func automationRequestsAreAnsweredWithoutTheApp() async throws {
        try StubPi.installAsEngine()
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        serve(h)
        let handler = try #require(h.server.onAutomationRequest)
        func ask(_ request: AutomationRequest) async -> AutomationOutcome {
            await withCheckedContinuation { done in handler(request) { done.resume(returning: $0) } }
        }
        let automation = Automation(name: "nightly triage", prompt: "Triage", cwd: h.dir.path, enabled: true)
        #expect(await ask(.create(automation: automation, start: true)) == .ok)
        let run = try #require(h.server.state.automations.first?.agentID)
        guard case .automations(let infos) = await ask(.list) else { Issue.record("expected a list"); return }
        #expect(infos.map(\.name) == ["nightly triage"] && infos.first?.agentStatus != nil)
        #expect(await ask(.start(automationID: automation.id)) != .ok, "a live run refuses a second")
        #expect(await ask(.delete(automationID: automation.id)) == .ok)
        try await eventuallyOnMain("the automation and its run to go") {
            h.server.state.automations.isEmpty && !h.server.state.agents.contains { $0.id == run }
        }
    }

    @Test func aSavedScheduleKeepsItsAnchorUntilItsRuleChanges() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        serve(h)
        let handler = try #require(h.server.onAutomationRequest)
        func ask(_ request: AutomationRequest) async -> AutomationOutcome {
            await withCheckedContinuation { done in handler(request) { done.resume(returning: $0) } }
        }
        func start() -> Double? {
            guard case .schedule(let schedule) = h.server.state.automations.first?.trigger else { return nil }
            return schedule.start
        }
        let automation = Automation(name: "once", prompt: "Triage", cwd: h.dir.path,
                                    trigger: .schedule(AutomationSchedule(rrule: "FREQ=DAILY;COUNT=1")))
        func save(_ rrule: String) async -> AutomationOutcome {
            await ask(.update(automationID: automation.id, name: nil, prompt: nil, cwd: nil, enabled: nil,
                              settings: AutomationSettings(trigger: .schedule(AutomationSchedule(rrule: rrule)))))
        }
        #expect(await ask(.create(automation: automation, start: false)) == .ok)
        let created = try #require(start())
        #expect(await save("FREQ=DAILY;COUNT=1") == .ok)
        #expect(start() == created)
        #expect(await save("FREQ=DAILY;COUNT=2") == .ok)
        #expect(try #require(start()) > created)
    }

    /// Record what reaches the harness, before the test RPC process reports its own fixture model.
    private struct RunHarness: AgentHarness {
        let id = AgentEngine.kestrel
        let name = "Kestrel"
        let note = "fixture"
        let launches = Locked<[AgentID: String]>([:])
        func runs(_ config: NewAgentConfig) -> Bool { true }
        func models() -> ModelListing {
            ModelListing(models: ["acme/fast", "acme/large"], defaultModel: "acme/fast",
                         thinkingLevels: ["acme/fast": ["medium"], "acme/large": ["medium"]])
        }
        func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch) throws -> SessionCommand {
            launches.withValue { $0[agent.id] = launch.model }
            return SessionCommand(argv: StubPi.command, env: [:])
        }
    }

    @Test func scheduledRunsAndGoalStepsLaunchTheirPinnedHarness() async throws {
        try StubPi.installAsEngine()
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let harness = RunHarness()
        h.server.harnesses = [.kestrel: harness]
        h.server.setHarnesses(["kestrel": true])
        try await h.server.addSpace(Space(name: "acme-app", path: h.dir.path))
        serve(h)

        func run(pin: String?, loop: LoopSpec? = nil) async throws -> Agent {
            let automation = Automation(name: "Checkout", prompt: "Check latency", cwd: h.dir.path,
                                        trigger: .schedule(AutomationSchedule(rrule: "FREQ=WEEKLY;BYDAY=MO;BYHOUR=9")),
                                        workspace: .local, model: pin, loop: loop)
            try await h.server.addAutomation(automation)
            try await h.server.startAutomation(automation.id)
            func thread() -> Agent? { h.server.state.agents.first { $0.automationOrigin?.automationID == automation.id } }
            try await eventuallyOnMain("the scheduled thread to launch") {
                guard let agent = thread() else { return false }
                return harness.launches.withValue { $0[agent.id] != nil } || launch(of: agent.id) != nil
            }
            return try #require(thread())
        }

        let scheduled = try await run(pin: "kestrel:acme/large")
        #expect(scheduled.engine == .kestrel)
        #expect(harness.launches.withValue { $0[scheduled.id] } == "acme/large")
        var goal = LoopSpec(goal: "Reduce checkout latency", stepModels: LoopStepModels(suggest: LoopStepModel(model: "kestrel:acme/fast")))
        let pinned = try await run(pin: "stub/model-b", loop: goal)
        #expect(pinned.automationOrigin?.loopStep?.step == .suggest)
        #expect(harness.launches.withValue { $0[pinned.id] } == "acme/fast")
        goal.stepModels.suggest = LoopStepModel(model: "kestrel:acme/retired")
        let refused = Automation(name: "Checkout", prompt: "Check latency", cwd: h.dir.path,
                                 trigger: .schedule(AutomationSchedule(rrule: "FREQ=DAILY")),
                                 workspace: .local, model: "kestrel:acme/large", loop: goal)
        try await h.server.addAutomation(refused)
        try await h.server.startAutomation(refused.id)
        try await eventually("step fails without launching its parent model") { @Sendable in
            await h.server.enqueueValue { (try? h.server.loopStore.cycles(refused.id).last?.steps.last?.state) == .failed }
        }
        await #expect(throws: AgentStartFailure.self) { _ = try await run(pin: "kestrel:acme/retired") }
        let step = try await h.server.enqueue { @Sendable in try h.server.loopStore.cycles(refused.id).last?.steps.last }
        #expect(step?.startup?.phase == .admissionFailed && step?.startup?.delivery == .notSent)
        let retired = try #require(h.server.state.automations.first { $0.model == "kestrel:acme/retired" })
        let failed = await h.server.automationRuns(retired.id)
        #expect(failed.count == 1 && failed.first?.startup?.phase == .admissionFailed)
        #expect(failed.first?.startup?.recovery == .editModel && failed.first?.startup?.engine == .kestrel)
        #expect(harness.launches.current.count == 2)
        #expect(h.server.state.agents.count == 2)
    }

    private func sender(to agentID: AgentID, in dir: URL) -> Automation {
        Automation(name: "brief", prompt: "Brief me.", cwd: dir.path,
                   trigger: .schedule(AutomationSchedule(rrule: "FREQ=DAILY")), destination: .thread(agentID))
    }

    @Test func rollbackKeepsFetchedBranchRegisteredUntilMerged() async throws {
        let repo = try makeScratchRepo()
        try git(["commit", "--allow-empty", "-qm", "ahead"], in: repo)
        try git(["branch", "ahead"], in: repo)
        try git(["switch", "-c", "primary", "HEAD~1"], in: repo)
        try git(["fetch", repo.path, "ahead:refs/remotes/origin/main"], in: repo)
        let storage = WorktreeStorage()
        let created = try await storage.addLoopCheckout(repo: repo.path, branch: "loop/ahead", from: "origin/main")
        await #expect(throws: (any Error).self) {
            try await storage.rollbackLoopCheckout(created) { ShepherdState() }
        }
        #expect(try git(["worktree", "list", "--porcelain"], in: repo).contains("branch refs/heads/loop/ahead"))
        #expect(try git(["rev-parse", "loop/ahead"], in: repo) == git(["rev-parse", "origin/main"], in: repo))
        try git(["merge", "--ff-only", "origin/main"], in: repo)
        try await storage.rollbackLoopCheckout(created) { ShepherdState() }
        #expect(try git(["branch", "--list", "loop/ahead"], in: repo).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: created.path))
    }

    @Test(arguments: ["boundary", "delete", "clear"])
    func queuedAutomationAtNativeBoundary(action: String) async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let pi = try await PiAgent.launch(on: h)
        _ = try await pi.ready()
        serve(h)
        let reporter = try ExtensionClient(path: h.socketPath)
        defer { reporter.closeConnection() }
        try reporter.send(.helloAgent(agentID: pi.agent.id))
        let config = ["agentID": pi.agent.id.rawValue, "socket": h.socketPath]
        try JSONEncoder().encode(config).write(to: h.dir.appendingPathComponent("native-queue-boundary.json"))
        func deliver(_ text: String) async throws -> AutomationID {
            var spec = sender(to: pi.agent.id, in: h.dir)
            spec.prompt = text
            try await h.server.addAutomation(spec)
            try await h.server.startTriggeredRun(spec, events: [])
            guard case .message(let id, _, _) = try reporter.readReply() else { throw AgentStartFailure(message: "No message") }
            try reporter.send(.peerMessageReceived(agentID: pi.agent.id, deliveryID: id))
            return spec.id
        }
        let first = try await deliver("tools:1 first")
        _ = try await pi.snapshot { @Sendable in $0.running && $0.provisional.contains { $0.toolCallID != nil } }
        let second = try await deliver("tools:1 second")
        let pending = try #require(await h.server.automationRuns(second).last?.deliveryID)
        let queued = try await pi.snapshot { @Sendable in $0.queue?.items.contains { $0.id == pending } == true }
        if action == "boundary" {
            for command in [NativeQueueAction.steer(ids: [pending]), .sendNow(ids: [pending])] {
                let refused = try await pi.queue(command, from: queued)
                #expect(refused.failureCode == "automation_turn_busy")
            }
            #expect(pi.stdin("prompt").count == 1)
            #expect(await h.server.automationRuns(second).last?.startup?.phase == .pending)
        } else {
            let result = try await pi.queue(action == "clear" ? .clear : .delete(id: pending), from: queued)
            #expect(result.wasAccepted)
            let removed = try #require(await h.server.automationRuns(second).last)
            #expect(removed.endedAt != nil && removed.result == .stopped && removed.startup?.delivery == .notSent)
            #expect(await h.server.automationRuns(first).last?.endedAt == nil)
            let undo = try await pi.queue(.restore(ids: [pending], index: 0), from: queued)
            #expect(undo.failureCode == "queue_item_unavailable")
            #expect(await h.server.automationRuns(second).last == removed)
        }
        pi.finishTool(1)
        if action == "boundary" {
            _ = try await pi.waitForStdin("prompt", count: 2)
            #expect(FileManager.default.fileExists(atPath: h.dir.appendingPathComponent("native-queue-boundary-replies.jsonl").path))
            #expect(await h.server.automationRuns(first).last?.result == .finished)
            #expect(await h.server.automationRuns(second).last?.endedAt == nil)
            pi.finishTool(2)
        }
    }

    @Test(arguments: [false, true])
    func existingThreadSettlesOnlyItsConsumedDelivery(viaExtension: Bool) async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let pi = try await PiAgent.launch(on: h, engine: viaExtension ? nil : .kestrel)
        _ = try await pi.ready()
        serve(h)
        let reporter = viaExtension ? try ExtensionClient(path: h.socketPath) : nil
        defer { reporter?.closeConnection() }
        try reporter?.send(.helloAgent(agentID: pi.agent.id))
        let first = sender(to: pi.agent.id, in: h.dir)
        var other = sender(to: pi.agent.id, in: h.dir)
        other.prompt = "Second job"
        let second = other
        for spec in [first, second] { try await h.server.addAutomation(spec) }
        let prompts = [
            AutomationRunText.prompt(first, events: [], now: Date()): [["wait": "finish-first"], ["text": "first done"]],
            AutomationRunText.prompt(second, events: [], now: Date()): [["wait": "finish-second"], ["turnError": "second failed"]]
        ]
        try JSONEncoder().encode(["prompts": prompts]).write(to: h.dir.appendingPathComponent("project-script.json"))
        func deliver(_ spec: Automation) async throws {
            try await h.server.startTriggeredRun(spec, events: [])
            if let reporter {
                guard case .message(let id, _, _) = try reporter.readReply() else { throw AgentStartFailure(message: "No peer message") }
                try reporter.send(.peerMessageReceived(agentID: pi.agent.id, deliveryID: id))
            }
        }
        try await deliver(first)
        try await eventually("first delivery consumed") { @Sendable in
            await h.server.automationRuns(first.id).last?.startup?.phase == .active
        }
        try await deliver(second)
        let pending = try #require(await h.server.automationRuns(second.id).last?.deliveryID)
        try await eventually("second delivery queued on this thread") { @Sendable in
            try await pi.thread { $0.items.contains { $0.entry.id == pending } }
        }
        try Data().write(to: h.dir.appendingPathComponent("finish-first"))
        try await eventually("second turn consumed") { @Sendable in
            await h.server.automationRuns(second.id).last?.startup?.phase == .active
        }
        let finished = try #require(await h.server.automationRuns(first.id).last)
        #expect(finished.result == .finished && finished.endedAt != nil)
        #expect(await h.server.automationRuns(second.id).last?.endedAt == nil)
        try Data().write(to: h.dir.appendingPathComponent("finish-second"))
        try await eventually("second delivery failed") { @Sendable in
            await h.server.automationRuns(second.id).last?.result == .failed
        }
        let failed = try #require(await h.server.automationRuns(second.id).last)
        #expect(failed.failure == "second failed" && failed.unread && failed.endedAt != nil)
        #expect(await h.server.automationRuns(first.id).last == finished)
    }

    /// After a host start a thread nobody opened has no engine yet.
    @Test func anAutomationStartsItsThreadsEngineBeforeSendingToIt() async throws {
        try StubPi.installAsEngine()
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        h.server.serveStubThreads()
        serve(h)
        let space = Space(name: "acme-web", path: h.dir.path)
        try await h.server.addSpace(space)
        let id = AgentID()
        let pane = LeafPane(cwd: h.dir.path, agentID: id)
        let tab = ShepherdCore.Tab(spaceID: space.id, order: 0, layout: .leaf(pane))
        try await h.server.addAgent(Agent(id: id, name: "brief", spaceID: space.id, tabID: tab.id, paneID: pane.id), withTab: tab)
        let automation = sender(to: id, in: h.dir)
        try await h.server.addAutomation(automation)

        let server = h.server
        let run = Task { @MainActor in try await server.startTriggeredRun(automation, events: []) }
        try await eventuallyOnMain("the thread's engine to launch") { launch(of: id) != nil }
        let reporter = try ExtensionClient(path: h.socketPath)
        defer { reporter.closeConnection() }
        try reporter.send(.helloAgent(agentID: id))
        try await run.value

        guard case .message(_, let text, _) = try reporter.readReply() else { Issue.record("expected the message"); return }
        #expect(text.hasPrefix("Brief me."))
        #expect(StubPi.launches().filter { $0.env["SHEPHERD_AGENT_ID"] == id.rawValue }.count == 1)
        let runs = await h.server.automationRuns(automation.id)
        #expect(runs.count == 1 && runs.first?.endedAt == nil && runs.first?.failure == nil)
    }

    /// The same for a thread on another harness, whose engine is that harness's own.
    @Test(arguments: [AgentEngine.kestrel, .muse, .claude, .codex, .antigravity])
    func anAutomationStartsAnotherHarnessesThreadBeforeSendingToIt(_ engine: AgentEngine) async throws {
        try StubPi.installAsEngine()
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        h.server.harnesses = [engine: StubbedHarness(id: engine)]
        h.server.setHarnesses([engine.rawValue: true])
        // Kestrel is bundled here; the others start only once installed.
        if engine != .kestrel { try RefusedStartTests.install(engine, in: h.server.pi.home.deletingLastPathComponent()) }
        h.server.serveStubThreads()
        serve(h)
        let space = Space(name: "acme-web", path: h.dir.path)
        try await h.server.addSpace(space)
        let id = AgentID()
        let pane = LeafPane(cwd: h.dir.path, agentID: id)
        let tab = ShepherdCore.Tab(spaceID: space.id, order: 0, layout: .leaf(pane))
        var agent = Agent(id: id, name: "brief", spaceID: space.id, tabID: tab.id, paneID: pane.id)
        agent.engine = engine
        try await h.server.addAgent(agent, withTab: tab)
        let automation = sender(to: id, in: h.dir)
        try await h.server.addAutomation(automation)

        let server = h.server
        try await server.startTriggeredRun(automation, events: [])
        let session = try #require(h.server.state.tabs.first { $0.id == tab.id }?.layout.leaves.first?.sessionID)
        try await eventually("the harness thread to receive the loop prompt", timeout: .seconds(10)) { @Sendable in
            await withCheckedContinuation { continuation in
                server.queue.async {
                    guard let thread = server.rpcThread(forAgent: id) else { continuation.resume(returning: false); return }
                    thread.handle(.snapshot()) { result in
                        guard case .snapshot(let snap) = result else { continuation.resume(returning: false); return }
                        let hasPrompt = (snap.messages + snap.provisional).contains {
                            $0.role == "user" && $0.blocks.contains { $0.text.hasPrefix("Brief me.") }
                        }
                        continuation.resume(returning: hasPrompt)
                    }
                }
            }
        }
        #expect(await server.sessionInfo(sessionID: session)?.isAlive == true)
    }

    @Test func anAutomationLeavesAStoppedThreadToRetry() async throws {
        try StubPi.installAsEngine()
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        h.server.serveStubThreads()
        serve(h)
        let space = Space(name: "acme-web", path: h.dir.path)
        try await h.server.addSpace(space)
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: h.dir.path, model: "stub/model-a", thinking: .low)
        let id = try await h.server.startNewAgent(config, launch: AgentLaunchSettings(), defaultServiceTier: .standard)
        let agent = try #require(h.server.state.agents.first { $0.id == id })
        let session = try #require(paneSession(agent, on: h))
        try await eventually("the thread to serve", timeout: .seconds(20)) { @Sendable in await h.server.threadServes(sessionID: session) }
        let pid = try await h.server.enqueue { @Sendable in try #require(h.server.rpcThread(forAgent: id)).session.processIdentifier }
        #expect(kill(pid, SIGKILL) == 0)
        try await eventually("the engine to stop") { @Sendable in await h.server.sessionInfo(sessionID: session)?.isAlive != true }

        let automation = sender(to: id, in: h.dir)
        let error = await #expect(throws: AgentStartFailure.self) {
            try await h.server.startTriggeredRun(automation, events: [])
        }
        #expect(error?.message == "The loop's thread isn't running")
        #expect(StubPi.launches().filter { $0.env["SHEPHERD_AGENT_ID"] == id.rawValue }.count == 1)
    }

    @Test func aTriggeredRunStartsItsThreadOnAWorktree() async throws {
        try StubPi.installAsEngine()
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let repo = try makeScratchRepo()
        let space = Space(name: "acme-app", path: repo.path)
        try await h.server.addSpace(space)
        let automation = Automation(name: "issue loop", prompt: "Implement it.", cwd: repo.path,
                                    trigger: .github([GitHubTrigger(events: [.issueLabeled], labels: ["shepherd"])]))
        try await h.server.addAutomation(automation)
        serve(h)

        // Run now on a triggered automation: one event-less run.
        try await h.server.startAutomation(automation.id)
        let run = try #require(h.server.state.agents.first { $0.automationOrigin?.automationID == automation.id })
        #expect(run.spaceID == space.id)
        #expect(run.worktreeBranch?.hasPrefix("automation/issue-loop-") == true)
        let path = try #require(run.worktreePath)
        #expect(FileManager.default.fileExists(atPath: path) && path != repo.path)
        try await eventuallyOnMain("the run's pi to launch") { launch(of: run.id) != nil }
        #expect(launch(of: run.id)?.env["SHEPHERD_AUTOMATION"] == "1")
    }

    /// A delayed extension ack arriving after Stop on the destination thread must never
    /// bypass Stop or start an automation turn.
    @Test func stopCancelsDelayedPeerDeliveryBeforeExtensionAck() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let pi = try await PiAgent.launch(on: h)
        _ = try await pi.ready()
        serve(h)
        let reporter = try ExtensionClient(path: h.socketPath)
        defer { reporter.closeConnection() }
        try reporter.send(.helloAgent(agentID: pi.agent.id))

        var spec = sender(to: pi.agent.id, in: h.dir)
        spec.prompt = "tools:0 delayed after stop"
        try await h.server.addAutomation(spec)
        try await h.server.startTriggeredRun(spec, events: [])
        guard case .message(let deliveryID, _, _) = try reporter.readReply() else {
            Issue.record("expected peer delivery message"); return
        }

        // User presses Stop on the destination thread BEFORE the extension ack arrives.
        let snap = try await pi.snapshot()
        #expect(try await pi.request(.abort(expectedSessionID: snap.piSessionID, generation: snap.generation, operationID: UUID())).wasAccepted)

        // Extension ack now arrives late.
        try reporter.send(.peerMessageReceived(agentID: pi.agent.id, deliveryID: deliveryID))
        try await Task.sleep(for: .milliseconds(150))

        let run = try #require(await h.server.automationRuns(spec.id).last)
        #expect(run.result == .stopped && run.endedAt != nil && run.startup?.delivery == .notSent)
        let prompts = pi.stdin("prompt").compactMap { $0["message"] as? String }
            .filter { !$0.hasPrefix("/shepherd-goal ") }
        #expect(prompts.isEmpty, "late extension ack must not dispatch after Stop")
    }

    /// A reviewed automation delivery whose consent evidence goes stale while delayed in
    /// peerDeliveries or queued behind an active turn must fail closed without sending.
    @Test(arguments: ["delayedAck", "queuedTurn"])
    func reviewedExistingThreadDeliveryFailsClosedWhenHostChanges(stage: String) async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let pi = try await PiAgent.launch(on: h)
        let ready = try await pi.ready()
        serve(h)
        let reporter = try ExtensionClient(path: h.socketPath)
        defer { reporter.closeConnection() }
        try reporter.send(.helloAgent(agentID: pi.agent.id))

        var draft = sender(to: pi.agent.id, in: h.dir)
        draft.prompt = "tools:0 reviewed thread task"
        let spec = draft
        try await h.server.addAutomation(spec)
        let scope = try #require(AutomationDeliveryScope(request: .run, automation: spec, runs: [], cycles: []))

        if stage == "queuedTurn" {
            #expect(try await pi.send("tools:1 hold turn", from: ready).wasAccepted)
            _ = try await pi.snapshot { @Sendable in $0.running && $0.provisional.contains { $0.toolCallID != nil } }
        }

        try await h.server.startAutomation(spec.id, scope: scope)
        guard case .message(let deliveryID, _, _) = try reporter.readReply() else {
            Issue.record("expected peer delivery message"); return
        }

        if stage == "queuedTurn" {
            try reporter.send(.peerMessageReceived(agentID: pi.agent.id, deliveryID: deliveryID))
            let pending = try #require(await h.server.automationRuns(spec.id).last?.deliveryID)
            _ = try await pi.snapshot { @Sendable in $0.queue?.items.contains { $0.id == pending } == true }
        }

        // Host history changes unseen by the client while delivery is delayed/queued.
        try await h.server.enqueue { @Sendable in
            h.server.runLog.recordFailure(spec.id, trigger: nil, triggerURL: nil, message: "Unseen failure",
                                          startup: .init(phase: .failed, delivery: .uncertain))
        }

        if stage == "delayedAck" {
            try reporter.send(.peerMessageReceived(agentID: pi.agent.id, deliveryID: deliveryID))
        } else {
            pi.finishTool(1)
        }

        try await eventually("stale reviewed delivery to fail closed") { @Sendable in
            let runs = await h.server.automationRuns(spec.id)
            return runs.first { $0.deliveryID != nil }?.endedAt != nil
        }
        let deliveryRun = try #require(await h.server.automationRuns(spec.id).first { $0.deliveryID != nil })
        #expect(deliveryRun.result == .failed && deliveryRun.startup?.delivery == .notSent)
        #expect(deliveryRun.failure == AutomationDeliveryReview.changed)
        let snap = try await pi.snapshot()
        #expect(snap.queue?.items.contains { $0.id == deliveryRun.deliveryID } != true, "refused delivery must not stay queued")
        let automationPrompts = pi.stdin("prompt").compactMap { $0["message"] as? String }
            .filter { $0.contains("reviewed thread task") }
        #expect(automationPrompts.isEmpty)
    }

    /// Stop on a busy thread withdraws queued automation deliveries (never replayed on later human
    /// sends or via recovery checkpoints), refuses interrupt/subagent/edit on automation items,
    /// and preserves human queued notes paused.
    @Test func stopWithdrawsQueuedAutomationAndRecoveryNeverReplaysIt() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let pi = try await PiAgent.launch(on: h)
        let ready = try await pi.ready()
        serve(h)
        let reporter = try ExtensionClient(path: h.socketPath)
        defer { reporter.closeConnection() }
        try reporter.send(.helloAgent(agentID: pi.agent.id))

        #expect(try await pi.send("tools:1 hold turn", from: ready).wasAccepted)
        let working = try await pi.snapshot { @Sendable in $0.running && $0.provisional.contains { $0.toolCallID != nil } }

        let humanID = UUID()
        #expect(try await pi.send("human note", operationID: humanID, from: working).wasAccepted)

        var spec = sender(to: pi.agent.id, in: h.dir)
        spec.prompt = "tools:0 queued automation"
        try await h.server.addAutomation(spec)
        try await h.server.startTriggeredRun(spec, events: [])
        guard case .message(let deliveryID, _, _) = try reporter.readReply() else {
            Issue.record("expected peer delivery message"); return
        }
        try reporter.send(.peerMessageReceived(agentID: pi.agent.id, deliveryID: deliveryID))
        let pending = try #require(await h.server.automationRuns(spec.id).last?.deliveryID)
        let queued = try await pi.snapshot { @Sendable in
            let ids = $0.queue?.items.map(\.id) ?? []
            return ids.contains(humanID) && ids.contains(pending)
        }

        // Queue operations that could bypass turn isolation or delivery identity are refused.
        #expect(try await pi.queue(.interrupt(ids: [pending]), from: queued).failureCode == "automation_turn_busy")
        #expect(try await pi.queue(.subagent(id: pending), from: queued).failureCode == "unsupported")
        #expect(try await pi.queue(.edit(id: pending, text: "mutated"), from: queued).failureCode == "unsupported")

        // Recovery checkpoint on disk must keep only human queued input, never automation deliveries.
        let recoveryStore = AgentRecoveryStore(directory: h.dir.appendingPathComponent("agent-recovery"))
        let saved = try #require(try recoveryStore.checkpoint(for: pi.agent.id))
        #expect(saved.items.map(\.entry.id) == [humanID])

        // Stop withdraws the queued automation while preserving the human note paused.
        #expect(try await pi.request(.abort(expectedSessionID: queued.piSessionID, generation: queued.generation, operationID: UUID())).wasAccepted)
        let stoppedRun = try #require(await h.server.automationRuns(spec.id).last)
        #expect(stoppedRun.result == .stopped && stoppedRun.endedAt != nil && stoppedRun.startup?.delivery == .notSent)
        let afterStop = try await pi.snapshot { @Sendable in !$0.running }
        #expect(afterStop.queue?.items.map(\.id) == [humanID] && afterStop.queue?.paused == true)
        #expect(try await pi.queue(.restore(ids: [pending], index: 0), from: afterStop).failureCode == "queue_item_unavailable")

        // Legacy checkpoint restoration must also drop any closed automation delivery.
        let targetAgentID = pi.agent.id
        try await h.server.enqueue { @Sendable in
            let thread = try #require(h.server.rpcThread(forAgent: targetAgentID))
            let legacyItem = RPCThreadState.QueueItem(
                entry: NativeQueuedMessage(id: pending, text: "stale automation", sentAt: 1),
                images: [], goesAlone: true)
            let legacy = AgentRecoveryStore.Checkpoint(
                sessionID: thread.piSessionID ?? "", active: false, items: [legacyItem],
                pending: [], paused: true, mode: .all)
            thread.restoreRecovery(legacy)
            #expect(!thread.items.contains { $0.entry.id == pending })
        }

        // Sending a new human message resumes the human queue, never the withdrawn automation.
        let readyToResume = try await pi.snapshot { @Sendable in !$0.running && $0.queue?.items.map(\.id) == [humanID] }
        #expect(try await pi.send("tools:0 follow up", from: readyToResume).wasAccepted)
        try await eventually("follow up and human note to finish") { @Sendable in
            let snap = try await pi.snapshot()
            let prompts = pi.stdin("prompt").compactMap { $0["message"] as? String }
            return !snap.running && (snap.queue?.items.isEmpty ?? true) && prompts.contains("human note")
        }
        let sentPrompts = pi.stdin("prompt").compactMap { $0["message"] as? String }
        #expect(!sentPrompts.contains { $0.contains("queued automation") })
        #expect(sentPrompts.contains("human note"))
    }

    /// Stopping an automation while its unscoped launch is gated in bootstrap prevents the
    /// opening prompt from ever reaching Pi.
    @Test func stopDuringUnscopedBootstrapPreventsOpeningDispatch() async throws {
        try StubPi.installAsEngine()
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let server = h.server
        let gate = h.dir.appendingPathComponent("release"), log = h.dir.appendingPathComponent("stdin.jsonl")
        defer { try? Data().write(to: gate) }
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_GATE": gate.path, "STUB_PI_LOG": log.path]
        server.serveAutomations(server.headlessAutomationHosting(launch: { [launch] in launch }, defaults: { .stub }))
        let automation = Automation(name: "StopEarly", prompt: "tools:0 must not run", cwd: h.dir.path)
        try await server.addAutomation(automation)

        try await server.startAutomation(automation.id)
        try await server.stopAutomation(automation.id)
        try Data().write(to: gate)
        try await eventuallyOnMain("the stopped agent to be removed") { server.state.agents.isEmpty }
        try await Task.sleep(for: .milliseconds(150))
        let records = ((try? Data(contentsOf: log)) ?? Data()).split(separator: UInt8(ascii: "\n"))
        let prompts = records.compactMap { line -> String? in
            let record = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any]
            return record?["type"] as? String == "prompt" ? record?["message"] as? String : nil
        }.filter { !$0.hasPrefix("/shepherd-goal ") }
        #expect(prompts.isEmpty)
    }
}
