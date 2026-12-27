import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport
import Testing
@testable import ShepherdApp

/// A creation choice must reach the first turn, not become available only after creation.
@Suite("New thread composer", .mainActorExclusive)
@MainActor
struct NewThreadComposerTests {
    nonisolated static let models = ModelListing(models: ["openai/gpt-5", "fixture/plain"], defaultModel: "openai/gpt-5",
                                     withoutThinking: ["fixture/plain"],
                                     thinkingLevels: ["openai/gpt-5": ["off", "low", "medium", "high", "xhigh", "max"]],
                                     serviceTiers: ["openai/gpt-5": ["standard", "fast"]], contexts: ["openai/gpt-5": "400K"])

    @Test(arguments: [false, true])
    func aThreadCanStartWithoutASpaceAndRemainInActivity(hasSpace: Bool) async throws {
        try StubPi.installAsEngine()
        let app = try AppHarness(modelCatalog: { Self.models })
        app.settings.defaultModel = "openai/gpt-5"
        defer { app.stop() }
        let spaces = hasSpace ? [Fixture.space(path: app.dir.path)] : []
        let vm = try await app.start(with: ShepherdState(spaces: spaces))
        vm.openNewThread()
        let draft = vm.newThread
        draft.choose(host: nil, space: nil, vm: vm)
        try await eventuallyOnMain("standalone defaults to load") { !draft.loadingDefaults }
        #expect(draft.place == NewThreadPlace(host: nil, space: nil))
        #expect(!draft.offersWorktree(vm))
        draft.prompt = "tools:0 Research without a project"
        #expect(draft.blocker(vm) == nil)
        draft.send(vm)
        try await eventuallyOnMain("standalone creation to finish") { vm.selectedAgentID != nil && !draft.starting }
        #expect(draft.error == nil)
        let agent = try #require(vm.state.agents.first)
        let storage = try #require(vm.state.spaces.first { $0.id == agent.spaceID })
        let pane = try #require(vm.state.tabs.first { $0.id == agent.tabID }?.layout.leaves.first)
        #expect(storage.holdsThreads && storage.hidden)
        #expect(vm.visibleSpaces == spaces, "no user space is registered")
        #expect(pane.cwd.hasSuffix("/threads/\(agent.id.rawValue)"))
        #expect(vm.sidebarLists.activity.contains { $0.id == .local(agent.id) })
        vm.openNewThread()
        #expect(draft.place == NewThreadPlace(host: nil, space: nil), "reopening keeps No space")
    }

    /// Kestrel whose next answer waits until it is let go, as one that starts a process and asks a provider does.
    private final class SlowKestrel: AgentHarness, @unchecked Sendable {
        let id = AgentEngine.kestrel, name = "Kestrel", note = "Experimental"
        private let held = NSCondition()
        private var listed = ["acme/large"], holding = false

        func hold() { held.withLock { holding = true } }
        func letGo(listing models: [String]) {
            held.withLock {
                (listed, holding) = (models, false)
                held.broadcast()
            }
        }

        func models() -> ModelListing {
            held.withLock {
                while holding { held.wait() }
                return ModelListing(models: listed, defaultModel: listed.first)
            }
        }
        func runs(_ config: NewAgentConfig) -> Bool { true }
        func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch) throws -> SessionCommand {
            SessionCommand(argv: ["/bin/sh", "-c", "sleep 30"], env: [:])
        }
    }

    /// The models are read as the app connects, and New thread opens on them however long the harness takes to answer again.
    @Test func thePickerOpensOnTheLastModelsWhileAHarnessIsSlowAndThenTakesTheNewOnes() async throws {
        try StubPi.installAsEngine()
        let app = try AppHarness(modelCatalog: { Self.models })
        defer { app.stop() }
        app.settings.harnesses = ["pi": true, "kestrel": true]
        let kestrel = SlowKestrel()
        defer { kestrel.letGo(listing: []) }
        app.server.harnesses[.kestrel] = kestrel
        let vm = try await app.start(with: Fixture.state(spaces: [], agents: []))
        app.server.setHarnesses(app.settings.harnesses)
        try await eventuallyOnMain("the models, with no picker opened") {
            vm.remoteHosts.knownModels(hostID: nil)?.newThreadModels?.contains("kestrel:acme/large") == true
        }

        kestrel.hold()
        app.server.invalidateHarnessModels(.kestrel)
        vm.openNewThread()
        let draft = vm.newThread
        #expect(draft.harnessPicker?.harnesses.map(\.id) == [.pi, .kestrel], "the picker's first frame has its models")
        #expect(draft.listing?.models.contains("kestrel:acme/large") == true)
        try await eventuallyOnMain("the thread can start without the slow harness") { !draft.loadingDefaults }
        let chosen = "openai/gpt-5"
        draft.setModel(chosen)
        draft.prompt = "Plan a checkout"

        let firstRevision = vm.harnessAccountsRevision
        kestrel.letGo(listing: ["acme/next"])
        try await eventuallyOnMain("the host's background refresh") { vm.harnessAccountsRevision != firstRevision }
        draft.modelsChanged(vm)  // as NewThreadPage does
        try await eventuallyOnMain("the new models, with nothing pressed") { draft.listing?.models.contains("kestrel:acme/next") == true }
        #expect(draft.listing?.models.contains("kestrel:acme/large") == false)
        #expect(draft.model == chosen && draft.prompt == "Plan a checkout", "a draft being written keeps the model it shows")

        // Later, with the page still up: a change the host tells of reaches it, and the draft can be sent throughout.
        try await eventuallyOnMain("the page's own read to finish") { !draft.loadingDefaults }
        let revision = vm.harnessAccountsRevision
        kestrel.hold()
        app.server.invalidateHarnessModels(.kestrel)
        app.server.settingsChanged(.harnessAccounts)
        try await eventuallyOnMain("the host's word") { vm.harnessAccountsRevision != revision }
        draft.modelsChanged(vm)  // as NewThreadPage does
        kestrel.letGo(listing: ["acme/later"])
        try await eventuallyOnMain("the host's change") {
            #expect(!draft.loadingDefaults)
            return draft.listing?.models.contains("kestrel:acme/later") == true
        }
        #expect(draft.model == chosen)
    }

    @Test func setupAsksForAModelAndSendsOnlyOnTheOnePicked() async throws {
        try StubPi.installAsEngine()
        let app = try AppHarness(modelCatalog: { Self.models })
        defer { app.stop() }
        app.settings.harnesses = ["pi": true, "kestrel": true]
        app.server.harnesses[.kestrel] = NewDesignHarnessTests.ListedKestrel()
        let vm = try await app.start(with: Fixture.state(spaces: [], agents: []))
        app.server.setHarnesses(app.settings.harnesses)
        vm.openNewThread()
        let draft = vm.newThread
        draft.startFromSetup("Plan a checkout", harness: "kestrel", vm: vm)
        let asked = draft.pickerRequest.serial
        try await eventuallyOnMain("setup asks for a model") { draft.pickerRequest.serial > asked || draft.setupHarnessShown != nil }
        #expect(draft.pickerRequest.picker == .model && draft.setupHarnessShown == .kestrel)
        #expect(draft.model.isEmpty && draft.prompt == "Plan a checkout" && !draft.starting)
        #expect(app.server.state.agents.isEmpty, "no first model is picked, and nothing is sent")
        draft.setModel("kestrel:acme/large")
        draft.send(vm)
        try await eventuallyOnMain("the picked model to start") { vm.selectedAgentID != nil && !draft.starting }
        #expect(app.server.state.agents.map(\.engine) == [.kestrel])
        #expect(app.server.state.agents.first?.model == "acme/large")
    }

    @Test func setupNeverFallsBackToPiWhenKestrelHasNoModels() async throws {
        try StubPi.installAsEngine()
        let app = try AppHarness(modelCatalog: { Self.models })
        defer { app.stop() }
        let vm = try await app.start(with: Fixture.state(spaces: [], agents: []))
        vm.openNewThread()
        vm.newThread.startFromSetup("Keep my draft", harness: "kestrel", vm: vm)
        try await eventuallyOnMain("setup resolves the empty selection") { !vm.newThread.loadingDefaults }
        #expect(vm.newThread.prompt == "Keep my draft")
        #expect(vm.newThread.model.isEmpty)
        #expect(!vm.newThread.starting && app.server.state.agents.isEmpty)
    }

    @Test func aFreshDraftKeepsASentModelFromADisabledHarnessAndSaysWhy() async throws {
        try StubPi.installAsEngine()
        let app = try AppHarness(modelCatalog: { Self.models })
        defer { app.stop() }
        app.settings.harnesses = ["kestrel": true]
        app.server.harnesses[.kestrel] = NewDesignHarnessTests.ListedKestrel()
        let vm = try await app.start(with: Fixture.state(spaces: [], agents: []))
        app.server.setHarnesses(["kestrel": true])
        vm.openNewThread()
        let draft = vm.newThread
        try await eventuallyOnMain("both harnesses to load") { !draft.loadingDefaults && draft.listing?.models.contains("kestrel:acme/large") == true }
        draft.setModel("kestrel:acme/large")
        #expect(draft.selectedHarness == .kestrel)
        draft.prompt = "Plan a checkout"
        draft.send(vm)
        try await eventuallyOnMain("Kestrel creation to finish") { vm.selectedAgentID != nil && !draft.starting }
        #expect(vm.state.agents.first?.engine == .kestrel)
        vm.settings.harnesses = ["kestrel": false]
        app.server.setHarnesses(["kestrel": false])
        vm.openNewThread()
        try await eventuallyOnMain("the harness to read off") { !draft.loadingDefaults && draft.readiness(vm)?.keepsChoice == true }
        draft.prompt = "New task"
        #expect(draft.model == "kestrel:acme/large", "nothing is picked in its place")
        let blocked = try #require(draft.readiness(vm)?.card)
        #expect(blocked.title == "Kestrel is off on this Mac" && blocked.actions == [.turnOn(.kestrel), .chooseModel])
        draft.send(vm)
        #expect(!draft.starting && draft.prompt == "New task" && vm.state.agents.count == 1)
        draft.setModel("openai/gpt-5")
        #expect(draft.blocker(vm) == nil)
    }

    @Test func creationKeepsTheModelsFullThinkingSetAndTheChosenSpeed() async throws {
        try StubPi.installAsEngine()
        let app = try AppHarness(modelCatalog: { Self.models })
        app.settings.defaultModel = "openai/gpt-5"
        defer { app.stop() }
        app.settings.defaultThinking = .max
        app.settings.defaultServiceTier = .fast
        let space = Fixture.space(path: app.dir.path)
        let vm = try await app.start(with: ShepherdState(spaces: [space]))
        vm.openNewThread()
        let draft = vm.newThread
        try await eventuallyOnMain("creation capabilities to load") { !draft.loadingDefaults }
        #expect(draft.thinkingLevels(vm) == [.off, .low, .medium, .high, .xhigh, .max])
        #expect(draft.serviceTiers(vm) == [.standard, .fast] && draft.serviceTier == .fast)
        #expect(draft.catalog?.model("openai/gpt-5")?.thinking == "Off, Low, Medium, High, Extra high, Max")
        #expect(draft.catalog?.model("openai/gpt-5")?.context == "400K")
        draft.setModel("fixture/plain")
        #expect(draft.thinkingLevels(vm).isEmpty && draft.serviceTiers(vm).isEmpty)
        #expect(draft.thinkingLevel(vm) == .off && draft.thinking == .max,
                "a non-reasoning model starts with Off without erasing the choice for a later reasoning model")
        draft.setModel("openai/gpt-5")
        draft.setThinking(.minimal)
        #expect(draft.thinkingLevel(vm) == .low, "a null mapping clamps to the nearest supported level")
        draft.setThinking(.xhigh)
        draft.setServiceTier(.standard)
        vm.openNewThread()
        try await eventuallyOnMain("the reopened draft to load") { !draft.loadingDefaults }
        #expect(draft.thinking == .xhigh && draft.serviceTier == .standard, "explicit picks survive reopening")
        draft.prompt = "tools:0 First task"
        draft.send(vm)
        try await eventuallyOnMain("creation to finish") { vm.selectedAgentID != nil && !draft.starting }
        let agent = try #require(vm.state.agents.first)
        #expect(agent.thinkingLevel == .xhigh && agent.serviceTier == .standard)
        #expect(ServiceTierFile.read(for: agent.id, in: app.server.pi.files) == .standard)
    }

    @Test func anUnavailableCatalogDoesNotGuessAwayTheRequestedThinkingLevel() async throws {
        try StubPi.installAsEngine()
        let app = try AppHarness(modelCatalog: { ModelListing(models: [], defaultModel: nil, failedHarnesses: ["pi"]) })
        app.settings.defaultModel = "openai/gpt-5"
        defer { app.stop() }
        app.settings.defaultThinking = .max
        let space = Fixture.space(path: app.dir.path)
        let vm = try await app.start(with: ShepherdState(spaces: [space]))
        vm.openNewThread()
        let draft = vm.newThread
        try await eventuallyOnMain("the empty catalog to finish loading") { !draft.loadingDefaults }
        #expect(draft.thinkingLevel(vm) == .max, "the chip agrees with the level creation sends")
        draft.prompt = "tools:0 First task"
        draft.send(vm)
        #expect(!draft.starting && vm.state.agents.isEmpty, "nothing says the model can run")
        #expect(draft.model == "openai/gpt-5" && draft.prompt == "tools:0 First task" && draft.readiness(vm)?.card?.actions.first == .tryAgain)
    }

    @Test func aRemoteCreationUsesHostDefaultsAndSendsItsSpeedBeforeTheFirstTurn() async throws {
        try StubPi.installAsEngine()
        let local = try AppHarness(), remote = try RemoteHostHarness(modelCatalog: { Self.models })
        remote.host.settings.defaultModel = "openai/gpt-5"
        defer { local.stop(); remote.stop() }
        // A level the host's pi has too: the host fits a default it can't run to the nearest one.
        remote.host.settings.defaultThinking = .xhigh
        remote.host.settings.defaultServiceTier = .fast
        let space = Fixture.space("remote", path: remote.host.dir.path)
        try await remote.host.start(with: ShepherdState(spaces: [space]))
        let vm = try await local.start()
        let connection = try await remote.connect(local.remoteHosts)
        vm.openNewThread(in: space.id, hostID: connection.id)
        let draft = vm.newThread
        try await eventuallyOnMain("host capabilities to load") { !draft.loadingDefaults }
        #expect(draft.thinking == .xhigh && draft.serviceTier == .fast)
        #expect(draft.thinkingLevels(vm) == [.off, .low, .medium, .high, .xhigh, .max])
        #expect(draft.serviceTiers(vm) == [.standard, .fast])
        draft.setServiceTier(.standard)
        draft.prompt = "tools:0 First remote task"
        draft.send(vm)
        try await eventuallyOnMain("remote creation to finish") { vm.selectedRemoteAgent != nil && !draft.starting }
        let agent = try #require(remote.host.server.state.agents.first)
        #expect(agent.thinkingLevel == .xhigh && agent.serviceTier == .standard, "the page overrides the host's Fast default before launch")
        #expect(ServiceTierFile.read(for: agent.id, in: remote.host.server.pi.files) == .standard)
    }

    /// A new worktree thread on another Mac goes in one request: the host resolves the base (and fetches, once) as it makes
    /// the checkout, so Send never waits on a separate base lookup first.
    @Test func aRemoteWorktreeThreadStartsWithoutAskingForItsBaseFirst() async throws {
        try StubPi.installAsEngine()
        let repo = try makeScratchRepo()
        defer { try? FileManager.default.removeItem(at: repo) }
        let local = try AppHarness(), remote = try RemoteHostHarness(modelCatalog: { Self.models })
        remote.host.settings.defaultModel = "openai/gpt-5"
        defer { local.stop(); remote.stop() }
        let space = Fixture.space("remote", path: repo.path)
        try await remote.host.start(with: ShepherdState(spaces: [space]))
        let vm = try await local.start()
        let connection = try await remote.connect(local.remoteHosts)
        vm.openNewThread(in: space.id, hostID: connection.id)
        let draft = vm.newThread
        try await eventuallyOnMain("host defaults to load") { !draft.loadingDefaults }
        let asked = Locked(0)
        let serve = try #require(remote.host.server.onRemoteCreationOptions)
        remote.host.server.onRemoteCreationOptions = { space, cwd, fetch, done in
            asked.withValue { $0 += 1 }
            serve(space, cwd, fetch, done)
        }
        draft.worktree = true
        draft.prompt = "tools:0 Remote worktree task"
        draft.send(vm)
        try await eventuallyOnMain("remote creation to finish", timeout: .seconds(60)) {
            vm.selectedRemoteAgent != nil && !draft.starting
                && remote.host.server.state.agents.first?.worktreePath.map { FileManager.default.fileExists(atPath: "\($0)/README.md") } == true
                && remote.host.server.state.agents.first?.worktreeBase == "main"
        }
        #expect(asked.current == 0, "no base lookup before the thread starts")
    }

    /// A repo whose `git worktree add` waits for `gate` in the new checkout's parent folder (its post-checkout hook), or fails
    /// when `fails` (at once with no `gate`, else once it opens): a checkout as slow, or as broken, as the test needs.
    private func heldCheckoutRepo(gate: String?, fails: Bool = false) throws -> URL {
        let repo = try makeScratchRepo()
        let hook = repo.appendingPathComponent(".git/hooks/post-checkout")
        let script = gate.map { gate in """
            #!/bin/sh
            # Only the new worktree's checkout waits; the repo's own checkouts don't.
            [ "$(git rev-parse --show-toplevel)" = "\(repo.path)" ] && exit 0
            i=0; while [ ! -e "\(repo.path)/../\(gate)" ] && [ $i -lt 600 ]; do sleep 0.05; i=$((i+1)); done
            exit \(fails ? 1 : 0)

            """ } ?? "#!/bin/sh\nexit 1\n"
        try script.write(to: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
        return repo
    }

    /// A new worktree thread on another Mac shows, selected, as the host adds it, while its checkout is still being made: this
    /// Mac chose its id, so it needs no answer first. Send takes another draft then.
    @Test func aRemoteWorktreeThreadShowsBeforeItsCheckoutIsMade() async throws {
        try StubPi.installAsEngine()
        let gate = "release-checkout-\(UUID().uuidString)"
        let repo = try heldCheckoutRepo(gate: gate)
        let gateFile = repo.deletingLastPathComponent().appendingPathComponent(gate)
        defer { try? FileManager.default.removeItem(at: repo); try? FileManager.default.removeItem(at: gateFile) }
        let local = try AppHarness(), remote = try RemoteHostHarness(modelCatalog: { Self.models })
        remote.host.settings.defaultModel = "openai/gpt-5"
        defer { local.stop(); remote.stop() }
        let space = Fixture.space("remote", path: repo.path)
        try await remote.host.start(with: ShepherdState(spaces: [space]))
        let vm = try await local.start()
        let connection = try await remote.connect(local.remoteHosts)
        vm.openNewThread(in: space.id, hostID: connection.id)
        let draft = vm.newThread
        try await eventuallyOnMain("host defaults to load") { !draft.loadingDefaults }
        draft.worktree = true
        draft.prompt = "tools:0 Remote worktree task"
        draft.send(vm)
        try await eventuallyOnMain("the thread to show while its checkout waits") {
            vm.selectedRemoteAgent != nil && vm.destination == nil && draft.prompt.isEmpty && !draft.starting
        }
        let ref = try #require(vm.selectedRemoteAgent)
        #expect(remote.host.server.state.agents.map(\.id) == [ref.agentID], "the id this Mac chose")
        #expect(remote.host.server.state.agents.first?.worktreePath.map { FileManager.default.fileExists(atPath: "\($0)/README.md") } != true,
                "the checkout is still being made")
        let store = vm.remoteThreadStores.store(for: ref)
        #expect(store.snapshot.map { String(describing: $0).contains("Remote worktree task") } == true, "its opening prompt shows")
        // Shown, the thread asks its host as its view does. The host has no pi for it yet: what it says meanwhile keeps the
        // prompt on screen, and a send goes.
        let viewing = Task { @MainActor in await store.run(request: { try await vm.remoteHosts.nativeThread(ref, request: $0) }) }
        defer { viewing.cancel() }
        try await eventuallyOnMain("the host to be asked for the thread") { store.snapshot?.preview == true || store.starting }
        #expect(store.snapshot.map { String(describing: $0).contains("Remote worktree task") } == true, "its opening prompt still shows")
        #expect(store.loadError == nil && store.acceptsSend)

        FileManager.default.createFile(atPath: gateFile.path, contents: nil)
        try await eventuallyOnMain("the checkout to finish", timeout: .seconds(60)) {
            remote.host.server.state.agents.first?.worktreePath.map { FileManager.default.fileExists(atPath: "\($0)/README.md") } == true
        }
        #expect(vm.selectedRemoteAgent == ref)
    }

    /// The checkout fails after the thread showed: the host removes it, and the draft and the page come back with the reason.
    @Test func aRemoteThreadWhoseCheckoutFailsBringsTheDraftBack() async throws {
        try StubPi.installAsEngine()
        let repo = try heldCheckoutRepo(gate: nil, fails: true)
        defer { try? FileManager.default.removeItem(at: repo) }
        let local = try AppHarness(), remote = try RemoteHostHarness(modelCatalog: { Self.models })
        remote.host.settings.defaultModel = "openai/gpt-5"
        defer { local.stop(); remote.stop() }
        let space = Fixture.space("remote", path: repo.path)
        try await remote.host.start(with: ShepherdState(spaces: [space]))
        let vm = try await local.start()
        let connection = try await remote.connect(local.remoteHosts)
        vm.openNewThread(in: space.id, hostID: connection.id)
        let draft = vm.newThread
        try await eventuallyOnMain("host defaults to load") { !draft.loadingDefaults }
        draft.worktree = true
        draft.prompt = "tools:0 Doomed task"
        draft.send(vm)
        try await eventuallyOnMain("the draft and the page to come back", timeout: .seconds(60)) {
            draft.error != nil && draft.prompt == "tools:0 Doomed task" && vm.destination != nil && !draft.starting
        }
        #expect(remote.host.server.state.agents.isEmpty)
    }

    /// The connection drops while the host still makes the checkout. The host goes on, so this is no failure: nothing comes
    /// back to send a second time. A checkout that fails after that still brings the draft back.
    @Test(arguments: [false, true])
    func aDroppedConnectionWhileAThreadStartsIsDecidedByTheHost(checkoutFails: Bool) async throws {
        try StubPi.installAsEngine()
        let gate = "release-checkout-\(UUID().uuidString)"
        let repo = try heldCheckoutRepo(gate: gate, fails: checkoutFails)
        let gateFile = repo.deletingLastPathComponent().appendingPathComponent(gate)
        defer { try? FileManager.default.removeItem(at: repo); try? FileManager.default.removeItem(at: gateFile) }
        let local = try AppHarness(), remote = try RemoteHostHarness(modelCatalog: { Self.models })
        remote.host.settings.defaultModel = "openai/gpt-5"
        defer { local.stop(); remote.stop() }
        let space = Fixture.space("remote", path: repo.path)
        try await remote.host.start(with: ShepherdState(spaces: [space]))
        let vm = try await local.start()
        let connection = try await remote.connect(local.remoteHosts)
        vm.openNewThread(in: space.id, hostID: connection.id)
        let draft = vm.newThread
        try await eventuallyOnMain("host defaults to load") { !draft.loadingDefaults }
        draft.worktree = true
        draft.prompt = "tools:0 Task across a drop"
        draft.send(vm)
        try await eventuallyOnMain("the thread to show while its checkout waits") { vm.selectedRemoteAgent != nil && draft.prompt.isEmpty }
        let ref = try #require(vm.selectedRemoteAgent)
        local.remoteHosts.reconnect(id: connection.id)
        try await eventuallyOnMain("the host to be connected again", timeout: .seconds(30)) { connection.phase == .connected }
        #expect(vm.heldRemoteSelections.contains(ref.agentID) && draft.prompt.isEmpty && draft.error == nil)

        FileManager.default.createFile(atPath: gateFile.path, contents: nil)
        try await eventuallyOnMain("the send to end", timeout: .seconds(60)) { vm.heldRemoteSelections.isEmpty }
        if checkoutFails {
            #expect(draft.error != nil && draft.prompt == "tools:0 Task across a drop" && vm.destination != nil)
            #expect(remote.host.server.state.agents.isEmpty)
        } else {
            #expect(draft.error == nil && draft.prompt.isEmpty && vm.selectedRemoteAgent == ref && vm.destination == nil)
            #expect(remote.host.server.state.agents.map(\.id) == [ref.agentID])
        }
    }

    /// The connection drops before the host's push of the new thread arrives: it opens from the state the next one brings.
    @Test func aThreadWhosePushWasLostOpensAfterReconnecting() async throws {
        try StubPi.installAsEngine()
        let local = try AppHarness(), remote = try RemoteHostHarness(modelCatalog: { Self.models })
        remote.host.settings.defaultModel = "openai/gpt-5"
        defer { local.stop(); remote.stop() }
        let space = Fixture.space("remote", path: remote.host.dir.path)
        try await remote.host.start(with: ShepherdState(spaces: [space]))
        let vm = try await local.start()
        let connection = try await remote.connect(local.remoteHosts)
        vm.openNewThread(in: space.id, hostID: connection.id)
        let draft = vm.newThread
        try await eventuallyOnMain("host defaults to load") { !draft.loadingDefaults }
        let start = try #require(remote.host.server.onRemoteCreateAgent)
        let store = local.remoteHosts, hostID = connection.id
        remote.host.server.onRemoteCreateAgent = { request, completion in
            start(request, completion)
            // In the same main-actor turn, before the host has added the thread: no push of it reaches this connection.
            MainActor.assumeIsolated { store.reconnect(id: hostID) }
        }
        draft.prompt = "tools:0 Unheard task"
        draft.send(vm)
        try await eventuallyOnMain("the thread to open", timeout: .seconds(30)) { vm.selectedRemoteAgent != nil && !draft.starting }
        #expect(draft.error == nil && draft.prompt.isEmpty)
        #expect(remote.host.server.state.agents.map(\.id) == [vm.selectedRemoteAgent?.agentID])
    }

    /// An older host, which picks a new thread's id itself: the thread shows once it answers, as before.
    @Test func anOlderHostStillStartsARemoteThreadAndShowsItOnItsAnswer() async throws {
        try StubPi.installAsEngine()
        let local = try AppHarness(), remote = try RemoteHostHarness(modelCatalog: { Self.models })
        remote.host.settings.defaultModel = "openai/gpt-5"
        defer { local.stop(); remote.stop() }
        remote.host.server.advertisedCapabilities = RemoteProtocol.capabilities.filter { $0 != RemoteProtocol.createAgentIDCapability }
        let space = Fixture.space("remote", path: remote.host.dir.path)
        try await remote.host.start(with: ShepherdState(spaces: [space]))
        let vm = try await local.start()
        let connection = try await remote.connect(local.remoteHosts)
        vm.openNewThread(in: space.id, hostID: connection.id)
        let draft = vm.newThread
        try await eventuallyOnMain("host defaults to load") { !draft.loadingDefaults }
        draft.prompt = "tools:0 Older host task"
        draft.send(vm)
        try await eventuallyOnMain("the thread to show") { vm.selectedRemoteAgent != nil && !draft.starting && draft.prompt.isEmpty }
        #expect(remote.host.server.state.agents.map(\.id) == [vm.selectedRemoteAgent?.agentID])
        let error = await #expect(throws: RemoteHostClientError.self) {
            try await local.remoteHosts.createAgent(hostID: connection.id, spaceID: space.id, cwd: nil, model: nil, thinking: nil,
                                                    initialPrompt: "task", agentID: AgentID())
        }
        #expect(error?.rejectionCode == "update_required", "a chosen id is never sent to a host that would ignore it")
    }

    /// `SHEPHERD_START_TIMING=1`: a new worktree thread on another Mac, in a repo of 3,000 files, from Send to the thread shown and
    /// selected, and to its checkout made. Written to `SHEPHERD_START_TIMING_OUT` when set.
    @Test(.enabled(if: HostStartTimingTests.benchmark, "set SHEPHERD_START_TIMING=1"))
    func measuresARemoteWorktreeThreadStart() async throws {
        try StubPi.installAsEngine()
        var files: [String: String] = [:]
        for i in 0..<3000 { files["src/module\(i / 100)/file\(i).swift"] = String(repeating: "let value\(i) = \(i)\n", count: 40) }
        let repo = try makeScratchRepo(files: files)
        defer { try? FileManager.default.removeItem(at: repo) }
        var shown: [Double] = [], made: [Double] = []
        for run in 0..<3 {
            let local = try AppHarness(), remote = try RemoteHostHarness(modelCatalog: { Self.models })
            defer { local.stop(); remote.stop() }
            let space = Fixture.space("remote", path: repo.path)
            try await remote.host.start(with: ShepherdState(spaces: [space]))
            let vm = try await local.start()
            let connection = try await remote.connect(local.remoteHosts)
            vm.openNewThread(in: space.id, hostID: connection.id)
            let draft = vm.newThread
            try await eventuallyOnMain("host defaults to load") { !draft.loadingDefaults }
            draft.worktree = true
            draft.prompt = "tools:0 Timed task \(run)"
            let sent = ContinuousClock.now
            func ms(_ d: Duration) -> Double { Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15 }
            draft.send(vm)
            try await eventuallyOnMain("shown", timeout: .seconds(60), poll: .milliseconds(1)) { vm.selectedRemoteAgent != nil }
            shown.append(ms(ContinuousClock.now - sent))
            try await eventuallyOnMain("checkout", timeout: .seconds(60), poll: .milliseconds(1)) {
                remote.host.server.state.agents.first?.worktreePath.map { FileManager.default.fileExists(atPath: "\($0)/src/module29/file2999.swift") } == true
            }
            made.append(ms(ContinuousClock.now - sent))
        }
        func line(_ name: String, _ values: [Double]) -> String {
            let sorted = values.sorted()
            return "\(name): median \(Int(sorted[sorted.count / 2])) ms, worst \(Int(sorted.last ?? 0)) ms (n=\(values.count))"
        }
        let report = ["a new worktree thread on another Mac, 3,000 files (ms from Send)", line("  shown and selected", shown),
                      line("  checkout made", made)].joined(separator: "\n")
        print(report)
        if let out = ProcessInfo.processInfo.environment["SHEPHERD_START_TIMING_OUT"] {
            try report.write(toFile: out, atomically: true, encoding: .utf8)
        }
    }

    @Test func anOlderHostHidesCreationSpeedAndRefusesAnExplicitOverride() async throws {
        let local = try AppHarness(), remote = try RemoteHostHarness(modelCatalog: { Self.models })
        defer { local.stop(); remote.stop() }
        remote.host.server.advertisedCapabilities = RemoteProtocol.capabilities.filter { $0 != RemoteProtocol.createAgentServiceTierCapability }
        let space = Fixture.space("remote", path: remote.host.dir.path)
        try await remote.host.start(with: ShepherdState(spaces: [space]))
        let vm = try await local.start()
        let connection = try await remote.connect(local.remoteHosts)
        vm.openNewThread(in: space.id, hostID: connection.id)
        try await eventuallyOnMain("older host defaults to load") { !vm.newThread.loadingDefaults }
        #expect(vm.newThread.serviceTiers(vm).isEmpty)
        let error = await #expect(throws: RemoteHostClientError.self) {
            try await local.remoteHosts.createAgent(hostID: connection.id, spaceID: space.id, cwd: nil, model: nil,
                                                    thinking: nil, initialPrompt: "task", serviceTier: .fast)
        }
        #expect(error?.rejectionCode == "update_required")
        #expect(remote.host.server.state.agents.isEmpty)
    }
}
