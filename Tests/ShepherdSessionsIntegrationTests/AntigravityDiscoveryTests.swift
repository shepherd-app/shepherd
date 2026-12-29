import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdTestKit
import ShepherdTestSupport
import Testing
@testable import ShepherdSessions

@Suite("Antigravity discovery")
struct AntigravityDiscoveryTests {
    /// The stub is unsigned, so these accept it in place of Google's signature.
    private func discovery(_ root: URL, timeout: TimeInterval = 10) -> AntigravityDiscovery {
        AntigravityDiscovery(runtimes: HarnessRuntimeStore(root: root), loginPath: { ProcessInfo.processInfo.environment["PATH"] },
                             verify: { _ in }, timeout: timeout)
    }

    @Test func aFoundAgyIsAskedItsVersionOnceUntilItChanges() throws {
        let root = try makeScratchDirectory("agy")
        let stub = try StubAgy(installedIn: root)
        let discovery = discovery(root)
        #expect(discovery.snapshot == nil)
        guard case .ready(let version, let binary) = discovery.refresh() else {
            Issue.record("not ready: \(String(describing: discovery.snapshot))")
            return
        }
        #expect(version == "1.6.2" && binary.lastPathComponent == "agy")
        discovery.refresh()
        #expect(stub.launches().map(\.argv) == [["--version"]])
        let env = try #require(stub.launches().first?.env)
        #expect(env.contains("AGY_CLI_DISABLE_AUTO_UPDATE") && !env.contains { $0.hasSuffix("API_KEY") || $0.hasPrefix("SHEPHERD_") })

        // Updated in place, then removed.
        try stub.script(version: "1.4.8")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 60)], ofItemAtPath: stub.executable.path)
        #expect(discovery.refresh() == .tooOld(version: "1.4.8"))
        try FileManager.default.removeItem(at: stub.executable)
        // Nothing has to look to know that it is gone.
        #expect(discovery.snapshot == .missing)
        #expect(discovery.refresh() == .missing)
    }

    @Test func aVersionThatFailsOrNeverComesIsUnreadableAndAskedAgain() throws {
        let root = try makeScratchDirectory("agy")
        let stub = try StubAgy(installedIn: root, versionHangs: true)
        #expect(discovery(root, timeout: 1).refresh() == .unreadable)

        try stub.script(versionStatus: 1)
        let discovery = discovery(root)
        #expect(discovery.refresh() == .unreadable)
        try stub.script(version: "not a version")
        #expect(discovery.refresh() == .unreadable)
        try stub.script()
        #expect(discovery.refresh().reason == nil)
    }

    @Test func nothingFoundIsMissing() throws {
        #expect(discovery(try makeScratchDirectory("empty")).refresh() == .missing)
    }

    @Test func anAgyGoogleDidNotSignIsNeverRun() throws {
        let root = try makeScratchDirectory("agy")
        let stub = try StubAgy(installedIn: root)
        let discovery = AntigravityDiscovery(runtimes: HarnessRuntimeStore(root: root), loginPath: { nil })
        #expect(discovery.refresh() == .unsigned)
        #expect(stub.launches().isEmpty)
    }

    /// Automations and clients can name a model kept from before the switch was turned off.
    @Test @MainActor func aNewThreadIsRefusedUnlessTheSwitchIsOn() async throws {
        struct Reached: Error {}
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let root = try makeScratchDirectory("agy")
        let server = host.server, stub = try StubAgy(installedIn: root)
        let space = Space(name: "acme-web", path: host.dir.path)
        try await server.addSpace(space)
        let tabs = server.state.tabs.count
        let started = Locked([AgentEngine?]())
        // Its folder is made once the thread is added, before anything is launched: failing there starts no process.
        func start() async throws {
            let config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path, model: "antigravity:google/gemini-pro", thinking: .off)
            _ = try await server.startNewAgent(config, launch: AgentLaunchSettings(), defaultServiceTier: .standard, prepare: { id in
                let engine = server.state.agents.first { $0.id == id }?.engine
                started.withValue { $0.append(engine) }
                throw Reached()
            })
        }

        server.harnessOffer.antigravity = discovery(root)
        _ = server.harnessOffer.set(["antigravity": false])
        let off = await #expect(throws: AgentStartFailure.self) { try await start() }
        #expect(off?.message.hasPrefix("Antigravity is off in Settings") == true)
        #expect(started.current.isEmpty && server.state.agents.isEmpty && server.state.tabs.count == tabs)

        // Nothing has looked for agy yet, as when an automation fires with the host just up.
        _ = server.harnessOffer.set(["antigravity": true])
        server.harnessOffer.antigravity = discovery(root)
        server.harnesses[.antigravity] = AntigravityHarness(home: host.dir.appendingPathComponent("antigravity"),
                                                           discovery: server.harnessOffer.antigravity, catalog: AntigravityModelCache())
        await #expect(throws: Reached.self) { try await start() }
        #expect(started.current == [.antigravity])

        try stub.script(version: "1.4.8")
        server.harnessOffer.antigravity = discovery(root)
        server.harnesses[.antigravity] = AntigravityHarness(home: host.dir.appendingPathComponent("antigravity"),
                                                           discovery: server.harnessOffer.antigravity, catalog: AntigravityModelCache())
        let old = await #expect(throws: AgentStartFailure.self) { try await start() }
        #expect(old?.message.contains("1.4.8 is too old") == true)
        #expect(started.current.count == 1 && server.state.agents.isEmpty)
    }

    /// A run missed while the host was down fires as it comes up, before anything has looked for agy.
    @Test @MainActor func aRunPinnedToAntigravityWaitsForTheFirstLookForAgy() async throws {
        try StubPi.installAsEngine()
        struct Reached: Error {}
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let root = try makeScratchDirectory("agy")
        let server = host.server, stub = try StubAgy(installedIn: root)
        try await server.addSpace(Space(name: "acme-web", path: host.dir.path))
        let started = Locked([Agent]())
        // As above, it fails before anything is launched.
        server.automationHosting = .failingBeforeLaunch(on: server, started: started, Reached(), thinking: .low)
        func justUp(switchedOn: Bool = true) {
            let fresh = discovery(root)
            _ = server.harnessOffer.set(["antigravity": switchedOn])
            server.harnessOffer.antigravity = fresh
            server.harnesses[.antigravity] = AntigravityHarness(home: host.dir.appendingPathComponent("antigravity"), discovery: fresh,
                                                                catalog: AntigravityModelCache())
        }
        func automation(_ model: String?) async throws -> Automation {
            let automation = Automation(name: "Checkout", prompt: "Check latency", cwd: host.dir.path,
                                        trigger: .schedule(AutomationSchedule(rrule: "FREQ=WEEKLY;BYDAY=MO;BYHOUR=9")),
                                        workspace: .local, model: model)
            try await server.addAutomation(automation)
            return automation
        }

        justUp()
        let pinned = try await automation("antigravity:google/gemini-pro")
        let pinnedFailure = await #expect(throws: RecordedAutomationFailure.self) {
            try await server.startTriggeredRun(pinned, events: [])
        }
        #expect(pinnedFailure?.description == "Reached()")
        #expect(started.current.last?.engine == .antigravity && started.current.last?.model == "google/gemini-pro")

        // A loop step's own model.
        justUp()
        let loop = try await automation("stub/model-b")
        let stepFailure = await #expect(throws: RecordedAutomationFailure.self) {
            try await server.startLoopThread(loop, prompt: "Suggest", name: nil, branch: "loop/checkout",
                                             origin: AutomationOrigin(automationID: loop.id), model: "antigravity:google/gemini-pro")
        }
        #expect(stepFailure?.description == "Reached()")
        #expect(started.current.last?.engine == .antigravity && started.current.last?.model == "google/gemini-pro")

        // Agy reports reasoning only for its current model. Flash can inherit
        // a fallback but cannot verify a requested level.
        let flashFailure = await #expect(throws: RecordedAutomationFailure.self) {
            try await server.startLoopThread(loop, prompt: "Suggest", name: nil, branch: "loop/checkout",
                                             origin: AutomationOrigin(automationID: loop.id), model: "antigravity:google/gemini-flash")
        }
        #expect(flashFailure?.description == "Reached()")
        #expect(started.current.last?.engine == .antigravity && started.current.last?.model == "google/gemini-flash")
        let unknown = await #expect(throws: AgentStartFailure.self) {
            try await server.startLoopThread(loop, prompt: "Suggest", name: nil, branch: "loop/checkout",
                                             origin: AutomationOrigin(automationID: loop.id), model: "antigravity:google/gemini-flash", thinking: .low)
        }
        #expect(unknown?.automationAdmission?.recovery == .editThinking)
        #expect(unknown?.message == LaunchInventory.Problem.unknownThinking.localizedDescription)
        // Neither a retired model nor a disabled harness may start a substitute.
        justUp()
        let retired = try await automation("antigravity:google/retired")
        await #expect(throws: AgentStartFailure.self) { try await server.startTriggeredRun(retired, events: []) }
        #expect(started.current.count == 3)
        justUp(switchedOn: false)
        let disabled = try await automation("antigravity:google/gemini-pro")
        await #expect(throws: AgentStartFailure.self) { try await server.startTriggeredRun(disabled, events: []) }
        #expect(started.current.count == 3)
    }

    /// The other Macs place threads here by the report's models, and it is made before the first look for agy ends. The clock
    /// stands still, so only what the report is keyed by makes it again.
    @Test func theReadinessReportFollowsTheFirstLookForAgyAndTheSwitch() async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let root = try makeScratchDirectory("agy")
        let server = host.server, stub = try StubAgy(installedIn: root)
        let fresh = discovery(root), gemini = "antigravity:google/gemini-pro"
        server.harnesses[.antigravity] = AntigravityHarness(home: host.dir.appendingPathComponent("antigravity"), discovery: fresh,
                                                            catalog: AntigravityModelCache())
        server.harnessOffer.antigravity = fresh
        _ = server.harnessOffer.set(["antigravity": true])

        let now = Date(timeIntervalSince1970: 1_790_000_000)
        server.configureFleet(name: "MacBook Pro", advertises: false)
        server.configureFleet(clock: { now }, pressure: { [weak server] queue, facts in
            let sources = FleetPressureSources(cpuTicks: { FleetCPUTicks(user: 1, system: 0, idle: 1, nice: 0) },
                                               memory: { FleetMemoryPages(free: 1_000, inactive: 500, speculative: 0, pageSize: 1 << 20) },
                                               totalMemoryBytes: { 4_000 << 20 }, cpuCount: { 8 }, thermal: { .nominal },
                                               power: { (false, nil) }, pause: { _ in })
            return FleetPressure(queue: queue, clock: { now }, sampler: FleetPressureSampler(sources: sources), localFacts: facts,
                                 probe: { _ in FleetProbeResult() }, hardware: { ("MacBook Pro", "M4 Pro") }, interval: 3_600,
                                 offer: { [weak server] in await server?.fleetLaunchOffer() })
        })
        server.startFleetAndWait()
        /// Samples until the report's models are as `expected` says.
        func reported(_ what: String, _ expected: ([String]) -> Bool) async throws {
            try await eventually(what) {
                let models: [String]? = server.queue.sync {
                    server.fleet?.pressure.tick()
                    return server.fleet?.pressure.localReadiness?.models
                }
                return models.map(expected) ?? false
            }
        }

        try await reported("a report before the first look") { !$0.contains(gemini) }
        #expect(fresh.snapshot == nil)
        // Unknown until the look ends: named as unverified, so no other Mac reads it as missing, and never looked for by the report.
        #expect(server.queue.sync { server.fleet?.pressure.localReadiness?.unverifiedHarnesses }?.contains("antigravity") == true)
        server.refreshAntigravity()
        try await reported("Antigravity's models after a late first look") { $0.contains(gemini) }

        server.setHarnesses(["antigravity": false])
        try await reported("them gone with the switch off") { !$0.contains(gemini) }
        server.setHarnesses(["antigravity": true])
        try await reported("them back with the switch on") { $0.contains(gemini) }
    }

    /// Signed in with its list not read, a picker offers to ask again rather than to sign in, and asking doesn't wait out the
    /// failure the host keeps.
    @Test func aListThatFailedIsNamedAndAskedForAgainWhenAClientSaysSo() async throws {
        let remote = try RemoteHost(pi: Fixture.isolatedHarnessHome())
        defer { remote.stop() }
        let root = try makeScratchDirectory("agy")
        let server = remote.server, stub = try StubAgy(installedIn: root, acp: ["probeFails": "yes"])
        let found = discovery(root), gemini = "antigravity:google/gemini-pro"
        found.refresh()
        let harness = AntigravityHarness(home: remote.host.dir.appendingPathComponent("antigravity"), discovery: found,
                                         catalog: AntigravityModelCache())
        server.harnesses[.antigravity] = harness
        server.harnessOffer.antigravity = found
        _ = server.harnessOffer.set(["antigravity": true])
        let client = try await remote.typed()
        defer { client.disconnect() }

        let failed = try await client.listModels()
        #expect(failed.failedHarnesses == ["antigravity"] && failed.enabledHarnesses?.contains("antigravity") == true)
        try stub.script()
        let kept = try await client.listModels()
        #expect(kept.failedHarnesses == ["antigravity"], "an ordinary look takes the failure the host has")
        let again = try await client.listModels(retryFailed: true)
        #expect(again.failedHarnesses == nil && again.newThreadModels?.contains(gemini) == true)

        // Signed out, though its own answer didn't say so. The first picker read returns the kept list and refreshes behind it.
        try stub.script(signedIn: false, acp: ["probeFails": "yes"])
        harness.catalog.clear()
        server.harnessOffer.invalidate(.antigravity)
        try await eventually("the signed-out list without the kept model") {
            let out = try await client.listModels()
            return out.failedHarnesses == nil && out.newThreadModels?.contains(gemini) == false
        }
    }

    #if !SHEPHERD_MANAGED_ENGINES
    /// `ManagedHarnessOfferTests` has the managed build's, which also starts unpinned threads on the default.
    @Test func withPiOffAntigravityIsTheDefaultOnlyAlone() throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let server = host.server, kestrel = Listed(id: .kestrel, name: "Kestrel", listed: ["acme/large"])
        server.harnesses = [.antigravity: Listed(id: .antigravity, name: "Antigravity", listed: ["google/gemini-pro"]), .kestrel: kestrel]
        server.harnessOffer.antigravity = AntigravityDiscovery(found: .ready(version: "1.6.2", binary: host.dir.appendingPathComponent("agy")))

        server.setHarnesses(["pi": false, "kestrel": true, "antigravity": true])
        #expect(server.enabledHarnesses == [.kestrel, .antigravity])
        let both = server.offeredModels()
        #expect(both.enabledHarnesses == ["kestrel", "antigravity"])
        #expect(both.forNewThreads.models == ["kestrel:acme/large", "antigravity:google/gemini-pro"])
        #expect(both.forNewThreads.defaultModel == "kestrel:acme/large")

        server.setHarnesses(["pi": false, "antigravity": true])
        #expect(server.enabledHarnesses == [.antigravity])
        #expect(server.offeredModels().forNewThreads.defaultModel == "antigravity:google/gemini-pro")
    }

    private struct Listed: AgentHarness {
        let id: AgentEngine
        let name: String
        let listed: [String]
        var note: String { "" }
        func runs(_ config: NewAgentConfig) -> Bool { true }
        func models() -> ModelListing { ModelListing(models: listed, defaultModel: listed.first) }
        func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch) throws -> SessionCommand { SessionCommand(argv: ["/usr/bin/true"], env: [:]) }
    }
    #endif

    @Test @MainActor func aThreadNeedsAUsableAgyToStart() async throws {
        let host = try ScratchServer(pi: Fixture.isolatedHarnessHome())
        defer { host.stop() }
        let missing = discovery(host.dir)
        host.server.harnessOffer.antigravity = missing
        host.server.harnesses[.antigravity] = AntigravityHarness(home: host.dir.appendingPathComponent("antigravity"),
                                                                 discovery: missing)
        var made = Agent(name: "Test", spaceID: SpaceID(), tabID: TabID())
        made.engine = .antigravity
        let agent = made
        let failure = await #expect(throws: AgentStartFailure.self) {
            _ = try await host.server.spawnAgent(AgentSpawn(agent: agent, cwd: host.dir.path, settings: AgentLaunchSettings()))
        }
        #expect(failure?.message == "Install Antigravity in Settings → Antigravity to resume this thread.")
    }
}
