import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdTestKit
import ShepherdTestSupport
import Testing
@testable import ShepherdSessions

@Suite("Codex discovery")
struct CodexDiscoveryTests {
    private static let installed = "harnesses/codex/versions/0.154.0/bin/codex"

    /// A support folder with a shell script installed as its codex; it notes each launch in `launches`.
    private func install(_ body: String) throws -> URL {
        let folder = try makeScratchDirectory("codex")
        try FileManager.default.createDirectory(at: program(folder).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"active":"0.154.0"}"#.utf8).write(to: folder.appendingPathComponent("harnesses/codex/current.json"))
        try write(body, in: folder)
        return folder
    }

    private func program(_ folder: URL) -> URL { folder.appendingPathComponent(Self.installed) }

    private func write(_ body: String, in folder: URL) throws {
        try Data("#!/bin/sh\necho \"$*\" >> '\(folder.path)/launches'\n\(body)\n".utf8).write(to: program(folder))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program(folder).path)
    }

    private func launches(_ folder: URL) -> [String] {
        ((try? String(contentsOf: folder.appendingPathComponent("launches"), encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
    }

    /// The scripts are unsigned, so these accept them in place of OpenAI's signature.
    private func discovery(_ folder: URL, timeout: TimeInterval = 10) -> CodexDiscovery {
        CodexDiscovery(runtimes: HarnessRuntimeStore(root: folder.appendingPathComponent("harnesses")),
                       loginPath: { ProcessInfo.processInfo.environment["PATH"] }, verify: { _ in }, timeout: timeout)
    }

    private func says(_ version: String) -> String { "echo 'codex-cli \(version)'" }

    /// The fallback below resolves on Pi: a stub engine with a home no other test shares.
    private func isolatedHost() throws -> ScratchServer {
        try StubPi.installAsEngine()
        let dir = try makeScratchDirectory("codex-launch")
        let setup = PiSetup(engine: PiSetup.app.engine, home: dir.appendingPathComponent("pi"), userHome: dir.path)
        return try ScratchServer(dir: dir, pi: setup)
    }

    @Test func aFoundCodexIsAskedItsVersionOnceUntilItChanges() throws {
        let folder = try install(says("0.154.0"))
        let discovery = discovery(folder)
        #expect(discovery.snapshot == nil)
        guard case .ready(let version, let binary) = discovery.refresh() else {
            Issue.record("not ready: \(String(describing: discovery.snapshot))")
            return
        }
        #expect(version == "0.154.0" && binary.path == program(folder).path)
        discovery.refresh()
        #expect(launches(folder) == ["--version"])

        // Updated in place, then removed.
        try write(says("0.140.0"), in: folder)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 60)], ofItemAtPath: binary.path)
        #expect(discovery.refresh() == .tooOld(version: "0.140.0"))
        try FileManager.default.removeItem(at: binary)
        // Nothing has to look to know that it is gone.
        #expect(discovery.snapshot == .missing)
        #expect(discovery.refresh() == .missing)
    }

    @Test func aVersionThatFailsHangsOrIsGarbageIsUnreadableAndAskedAgain() throws {
        let hung = try install("sleep 30")
        #expect(discovery(hung, timeout: 1).refresh() == .unreadable)

        let folder = try install("exit 1")
        let discovery = discovery(folder)
        #expect(discovery.refresh() == .unreadable)
        try write("echo 'not a version'", in: folder)
        #expect(discovery.refresh() == .unreadable)
        try write(says("0.155.0"), in: folder)
        #expect(discovery.refresh().reason == nil)
    }

    @Test func aCodexOpenAIDidNotSignIsNeverRun() throws {
        let folder = try install(says("0.154.0"))
        let discovery = CodexDiscovery(runtimes: HarnessRuntimeStore(root: folder.appendingPathComponent("harnesses")), loginPath: { nil })
        #expect(discovery.refresh() == .unsigned)
        #expect(launches(folder).isEmpty)
    }

    /// A stand-in `app-server` that answers the model probe line by line.
    private func server(account: String, secondCursor: String = "null") -> String {
        """
        read -r hello; echo '{"id":1,"result":{}}'
        read -r initialized; read -r who
        echo '{"method":"account/updated","params":{}}'
        echo '{"id":2,"result":{"account":\(account),"requiresOpenaiAuth":true}}'
        read -r first; echo '{"id":3,"result":{"data":[{"model":"gpt-a","hidden":false,"isDefault":false}],"nextCursor":"2"}}'
        read -r second
        case "$second" in *'"cursor":"2"'*) echo '{"id":4,"result":{"data":[{"model":"gpt-b","hidden":false,"isDefault":true}],"nextCursor":\(secondCursor)}}';; esac
        """
    }

    @Test func everyPageOfModelsIsReadAndSignedOutOffersNone() throws {
        for (account, models) in [(#"{"type":"apiKey"}"#, ["openai/gpt-a", "openai/gpt-b"]), ("null", [])] {
            let folder = try install(server(account: account))
            let home = try makeScratchDirectory("codex-home")
            let listing = try CodexHarness.catalog(binary: program(folder), home: home,
                                                   environment: ["PATH": "/usr/bin:/bin", "CODEX_HOME": home.path])
            #expect(listing.models == models)
            #expect(listing.defaultModel == (models.isEmpty ? nil : "openai/gpt-b"))
            #expect(launches(folder) == [CodexConfiguration.serviceArguments.joined(separator: " ")])
        }
    }

    @Test func codexPaginationMustFinishBeforeInferringARoute() async throws {
        for cursor in ["null", "42", #""""#, #""2""#, #""3""#] {
            var body = server(account: #"{"type":"apiKey"}"#, secondCursor: cursor)
            // The picker follows any string. Launch must reject empty or repeated
            // cursors even when the next page would terminate successfully.
            if cursor == #""""# || cursor == #""2""# {
                body += "\nread -r page; echo '{\"id\":5,\"result\":{\"data\":[],\"nextCursor\":null}}'"
            } else if cursor == #""3""# {
                for id in 5...23 {
                    body += "\nread -r page; echo '{\"id\":\(id),\"result\":{\"data\":[],\"nextCursor\":\"\(id)\"}}'"
                }
            }
            let folder = try install(body)
            let binary = program(folder)
            let home = try makeScratchDirectory("codex-home")
            @Sendable func read(_ launch: Bool) throws -> ModelListing {
                try CodexHarness.catalog(binary: binary, home: home, environment: ["PATH": "/usr/bin:/bin", "CODEX_HOME": home.path],
                                         forLaunch: launch)
            }
            #expect(try read(false).models == ["openai/gpt-a", "openai/gpt-b"])
            let inventory = await LaunchSource.inventory([
                LaunchSource(engine: .codex, read: { try read(true) }, providers: ["openai"]),
                LaunchSource(engine: .pi, read: { ModelListing(models: ["openai/gpt-c"], defaultModel: nil) })
            ])
            if cursor == "null" {
                #expect(try inventory.resolve("openai/gpt-b").choice.engine == .codex)
                #expect(try inventory.resolve("openai/gpt-c").choice.engine == .pi)
            } else {
                #expect(throws: LaunchInventory.Problem.checking) { try inventory.resolve("openai/gpt-a") }
                #expect(throws: LaunchInventory.Problem.checking) { try inventory.resolve("openai/gpt-c") }
                #expect(try inventory.resolve("pi:openai/gpt-c").choice.engine == .pi)
            }
        }
    }

    @Test func discoveryCanListWhenLaunchCannotVerifyCodexAuth() throws {
        let folder = try install(server(account: "{}"))
        let home = try makeScratchDirectory("codex-home")
        func read(forLaunch: Bool) throws -> ModelListing {
            try CodexHarness.catalog(binary: program(folder), home: home, environment: ["PATH": "/usr/bin:/bin", "CODEX_HOME": home.path],
                                     forLaunch: forLaunch)
        }
        #expect(try read(forLaunch: false).models == ["openai/gpt-a", "openai/gpt-b"])
        #expect(throws: CodexHarness.Problem.self) { try read(forLaunch: true) }
    }

    @Test func launchResolutionUsesCurrentAccountNotPickerRows() async throws {
        func script(_ account: String) -> String {
            """
            if [ "$1" = --version ]; then \(says("0.154.0")); exit; fi
            \(server(account: account))
            """
        }
        let folder = try install(script(#"{"type":"apiKey"}"#))
        let pi = PiSetup(engine: .missing(app: folder), home: folder.appendingPathComponent("pi"))
        let host = SessionServer(socketPath: folder.appendingPathComponent("scratch.sock").path,
                                 stateURL: folder.appendingPathComponent("state.json"), pi: pi)
        host.harnesses = [.codex: CodexHarness(home: folder.appendingPathComponent("codex"), discovery: discovery(folder))]
        _ = host.harnessOffer.set(["pi": false, "codex": true])
        // A cold host has neither a picker answer nor evidence for an implicit Pi launch.
        #expect(host.harnessOffer.codex.snapshot == nil)
        await #expect(throws: LaunchInventory.Problem.invalidModel) { try await host.resolveLaunch(nil) }
        #expect(launches(folder).isEmpty)
        let launch = try await host.resolveLaunch("openai/gpt-a")
        #expect(launch.choice.qualified == "codex:openai/gpt-a")
        #expect(launch.thinking == nil && launch.choice.levels == nil)
        await #expect(throws: LaunchInventory.Problem.unknownThinking) {
            try await host.resolveLaunch("openai/gpt-a", thinking: .off, preference: .codex)
        }
        await #expect(throws: LaunchInventory.Problem.disabled) {
            try await host.resolveLaunch("openai/gpt-a", preference: .pi)
        }
        #expect(await host.launchInventory().choices.map(\.model) == ["openai/gpt-a", "openai/gpt-b"])
        try write(script("null"), in: folder)
        await #expect(throws: LaunchInventory.Problem.noModels) { try await host.resolveLaunch(launch.choice.qualified) }
        _ = host.harnessOffer.set(["pi": false, "codex": false])
        let count = launches(folder).count
        await #expect(throws: LaunchInventory.Problem.disabled) { try await host.resolveLaunch("codex:openai/gpt-b") }
        #expect(launches(folder).count == count)
    }

    /// Automations and clients can name a model kept from before the switch was turned off.
    @Test @MainActor func aNewThreadIsRefusedUnlessTheSwitchIsOn() async throws {
        struct Reached: Error {}
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        // The launch probes the harness's models, so the stand-in answers app-server as well as --version.
        let server = host.server, folder = try install("""
        if [ "$1" = --version ]; then \(says("0.154.0")); exit; fi
        \(self.server(account: #"{"type":"apiKey"}"#))
        """)
        let space = Space(name: "acme-web", path: host.dir.path)
        try await server.addSpace(space)
        let tabs = server.state.tabs.count
        let started = Locked([AgentEngine?]())
        // Its folder is made once the thread is added, before anything is launched: failing there starts no process.
        func start() async throws {
            let config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path, model: "codex:openai/gpt-a", thinking: .off)
            _ = try await server.startNewAgent(config, launch: AgentLaunchSettings(), defaultServiceTier: .standard, prepare: { id in
                let engine = server.state.agents.first { $0.id == id }?.engine
                started.withValue { $0.append(engine) }
                throw Reached()
            })
        }

        // The launch probes the harness's discovery: keep it coherent with the offer's.
        func useCodex() {
            let fresh = discovery(folder)
            server.harnessOffer.codex = fresh
            server.harnesses[.codex] = CodexHarness(home: host.dir.appendingPathComponent("codex"), discovery: fresh)
        }
        useCodex()
        _ = server.harnessOffer.set(["codex": false])
        let off = await #expect(throws: AgentStartFailure.self) { try await start() }
        #expect(off?.message.hasPrefix("Codex is off in Settings") == true)
        #expect(started.current.isEmpty && server.state.agents.isEmpty && server.state.tabs.count == tabs)

        // Nothing has looked for codex yet, as when an automation fires with the host just up.
        _ = server.harnessOffer.set(["codex": true])
        useCodex()
        await #expect(throws: Reached.self) { try await start() }
        #expect(started.current == [.codex])

        try write(says("0.140.0"), in: folder)
        useCodex()
        let old = await #expect(throws: AgentStartFailure.self) { try await start() }
        #expect(old?.message == CodexInstallation.Status.tooOld(version: "0.140.0").reason)
        #expect(started.current.count == 1 && server.state.agents.isEmpty)
    }

    /// A run missed while the host was down fires as it comes up, before anything has looked for codex.
    @Test @MainActor func aRunPinnedToCodexWaitsForTheFirstLookForCodex() async throws {
        struct Reached: Error {}
        let host = try isolatedHost()
        defer { host.stop() }
        let server = host.server
        let folder = try install("""
        if [ "$1" = --version ]; then \(says("0.154.0")); exit; fi
        \(self.server(account: #"{"type":"apiKey"}"#))
        """)
        try await server.addSpace(Space(name: "acme-web", path: host.dir.path))
        let started = Locked([Agent]())
        // As above, it fails before anything is launched.
        server.automationHosting = .failingBeforeLaunch(on: server, started: started, Reached())
        func justUp(switchedOn: Bool = true) throws {
            let fresh = discovery(folder)
            _ = server.harnessOffer.set(["codex": switchedOn])
            server.harnessOffer.codex = fresh
            server.harnesses[.codex] = CodexHarness(home: host.dir.appendingPathComponent("codex"), discovery: fresh)
        }
        func automation(_ model: String?) -> Automation {
            Automation(name: "Checkout", prompt: "Check latency", cwd: host.dir.path,
                       trigger: .schedule(AutomationSchedule(rrule: "FREQ=WEEKLY;BYDAY=MO;BYHOUR=9")), workspace: .local, model: model)
        }

        try justUp()
        await #expect(throws: Reached.self) { try await server.startTriggeredRun(automation("codex:openai/gpt-a"), events: []) }
        #expect(started.current.last?.engine == .codex && started.current.last?.model == "openai/gpt-a")

        // A loop step's own model.
        try justUp()
        let loop = automation("stub/model-b")
        await #expect(throws: Reached.self) {
            try await server.startLoopThread(loop, prompt: "Suggest", name: nil, branch: "loop/checkout",
                                             origin: AutomationOrigin(automationID: loop.id), model: "codex:openai/gpt-b")
        }
        #expect(started.current.last?.engine == .codex && started.current.last?.model == "openai/gpt-b")

        // One that really is gone, or off, still falls back.
        try justUp()
        await #expect(throws: Reached.self) { try await server.startTriggeredRun(automation("codex:openai/retired"), events: []) }
        #expect(started.current.last?.runsOnPi == true && started.current.last?.model == "stub/model-a")
        try justUp(switchedOn: false)
        await #expect(throws: Reached.self) { try await server.startTriggeredRun(automation("codex:openai/gpt-a"), events: []) }
        #expect(started.current.last?.runsOnPi == true && started.current.count == 4)
    }

    /// The other Macs place threads here by the report's models, and it is made before the first look for codex ends. The clock
    /// stands still, so only what the report is keyed by makes it again.
    @Test func theReadinessReportFollowsTheFirstLookForCodexAndTheSwitch() async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let server = host.server, model = "codex:openai/gpt-a"
        let folder = try install("""
        if [ "$1" = --version ]; then \(says("0.154.0")); exit; fi
        \(self.server(account: #"{"type":"apiKey"}"#))
        """)
        let fresh = discovery(folder)
        server.harnesses[.codex] = CodexHarness(home: host.dir.appendingPathComponent("codex"), discovery: fresh)
        server.harnessOffer.codex = fresh
        _ = server.harnessOffer.set(["codex": true])

        let now = Date(timeIntervalSince1970: 1_790_000_000)
        server.configureFleet(name: "MacBook Pro", advertises: false)
        server.configureFleet(clock: { now }, pressure: { [weak server] queue, facts in
            let sources = FleetPressureSources(cpuTicks: { FleetCPUTicks(user: 1, system: 0, idle: 1, nice: 0) },
                                               memory: { FleetMemoryPages(free: 1_000, inactive: 500, speculative: 0, pageSize: 1 << 20) },
                                               totalMemoryBytes: { 4_000 << 20 }, cpuCount: { 8 }, thermal: { .nominal },
                                               power: { (false, nil) }, pause: { _ in })
            return FleetPressure(queue: queue, clock: { now }, sampler: FleetPressureSampler(sources: sources), localFacts: facts,
                                 probe: { _ in FleetProbeResult() }, hardware: { ("MacBook Pro", "M4 Pro") }, interval: 3_600,
                                 models: { [weak server] in server?.fleetModels() })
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

        try await reported("a report before the first look") { !$0.contains(model) }
        #expect(fresh.snapshot == nil)
        server.refreshCodex()
        try await reported("Codex's models after a late first look") { $0.contains(model) }

        server.setHarnesses(["codex": false])
        try await reported("them gone with the switch off") { !$0.contains(model) }
        server.setHarnesses(["codex": true])
        try await reported("them back with the switch on") { $0.contains(model) }
    }

    /// Signing in or out changes neither the switch nor what was found, only what `invalidate` counts.
    @Test func theReadinessReportsKeyFollowsAnInvalidatedCatalog() throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let before = host.server.fleetLocalFacts().modelsKey
        host.server.invalidateHarnessModels(.codex)
        #expect(host.server.fleetLocalFacts().modelsKey != before)
    }

    /// Signed in with its list not read, a picker offers to ask again rather than to sign in, as for Antigravity.
    @Test func aListThatFailedIsNamedAndAskedForAgainWhenAClientSaysSo() async throws {
        let remote = try RemoteHost(pi: Fixture.isolatedHarnessHome())
        defer { remote.stop() }
        let server = remote.server, model = "codex:openai/gpt-a"
        func script(_ serves: String) -> String {
            """
            if [ "$1" = --version ]; then \(says("0.154.0")); exit; fi
            \(serves)
            """
        }
        let folder = try install(script("exit 3")), found = discovery(folder)
        found.refresh()
        server.harnesses[.codex] = CodexHarness(home: remote.host.dir.appendingPathComponent("codex"), discovery: found)
        _ = server.harnessOffer.set(["codex": true])
        let client = try await remote.typed()
        defer { client.disconnect() }

        let failed = try await client.listModels()
        #expect(failed.failedHarnesses == ["codex"] && failed.enabledHarnesses?.contains("codex") == true)
        try write(script(self.server(account: #"{"type":"apiKey"}"#)), in: folder)
        let again = try await client.listModels(retryFailed: true)
        #expect(again.failedHarnesses == nil && again.newThreadModels?.contains(model) == true)

        // The first picker read returns the kept list and refreshes behind it; signed out is not a failure to load.
        try write(script(self.server(account: "null")), in: folder)
        server.harnessOffer.invalidate(.codex)
        try await eventually("the signed-out list without the kept model") {
            let out = try await client.listModels()
            return out.failedHarnesses == nil && out.newThreadModels?.contains(model) == false
        }
    }

    /// codex is updated or removed by another process, and a thread's start or a model listing can be the first to look after.
    @Test func aChangedCodexIsToldWhoeverLooksFirst() async throws {
        // This process's own first look is a change too.
        CodexDiscovery.shared.refresh()
        let host = try RemoteHost()
        defer { host.stop() }
        let server = host.server
        let client = try await host.typed(capabilities: RemoteProtocol.clientCapabilities + [RemoteProtocol.harnessAccountsCapability])
        defer { client.disconnect() }
        func answers(_ version: String) -> String {
            """
            if [ "$1" = --version ]; then \(says(version)); exit; fi
            \(self.server(account: #"{"type":"apiKey"}"#))
            """
        }
        let folder = try install(answers("0.154.0")), found = discovery(folder)
        found.refresh()
        server.harnesses[.codex] = CodexHarness(home: host.host.dir.appendingPathComponent("codex"), discovery: found)
        _ = server.harnessOffer.set(["codex": true])
        let told = Locked(0)
        client.onSettingsChanged = { page in if page == .harnessAccounts { told.withValue { $0 += 1 } } }
        func update(to version: String, at seconds: TimeInterval) throws {
            try write(answers(version), in: folder)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: seconds)],
                                                  ofItemAtPath: program(folder).path)
        }

        var key = server.fleetLocalFacts().modelsKey
        try update(to: "0.155.0", at: 60)
        let listing = server.offeredModels()
        #expect(listing.newThreadModels?.contains("codex:openai/gpt-a") == true)
        #expect(server.fleetLocalFacts().modelsKey != key)
        try await eventually("a client to hear of what the listing found") { told.current == 1 }

        key = server.fleetLocalFacts().modelsKey
        try update(to: "0.140.0", at: 120)
        var made = Agent(name: "Test", spaceID: SpaceID(), tabID: TabID())
        made.engine = .codex
        let agent = made, directory = host.host.dir.path
        await #expect(throws: AgentStartFailure.self) {
            _ = try await server.spawnAgent(AgentSpawn(agent: agent, cwd: directory, settings: AgentLaunchSettings()))
        }
        #expect(server.fleetLocalFacts().modelsKey != key)
        try await eventually("a client to hear of what the start found") { told.current == 2 }

        // An unchanged one is not news.
        key = server.fleetLocalFacts().modelsKey
        found.refresh()
        #expect(server.fleetLocalFacts().modelsKey == key)
    }

    @Test @MainActor func aThreadNeedsAUsableCodexToStart() async throws {
        let host = try ScratchServer()
        defer { host.stop() }
        let empty = discovery(host.dir)
        host.server.harnesses[.codex] = CodexHarness(home: host.dir.appendingPathComponent("codex"), discovery: empty)
        var made = Agent(name: "Test", spaceID: SpaceID(), tabID: TabID())
        made.engine = .codex
        let agent = made
        let failure = await #expect(throws: AgentStartFailure.self) {
            _ = try await host.server.spawnAgent(AgentSpawn(agent: agent, cwd: host.dir.path, settings: AgentLaunchSettings()))
        }
        #expect(failure?.message == "Install Codex in Settings → Codex to resume this thread.")
    }
}
