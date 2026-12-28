import Foundation
import os
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions

struct LaunchReadinessTests {
    @Test func codexAccountReadRequiresSupportedAccountOrBooleanWaiver() throws {
        func ready(_ json: String) throws -> Bool {
            let result = try JSONSerialization.jsonObject(with: Data(json.utf8))
            return try CodexHarness.accountReady(#require(result as? [String: Any]))
        }
        #expect(try ready(#"{"account":{"type":"chatgpt","email":"user@example.invalid","planType":"plus"},"requiresOpenaiAuth":true}"#))
        #expect(try ready(#"{"account":{"type":"apiKey"},"requiresOpenaiAuth":true}"#))
        #expect(try ready(#"{"account":null,"requiresOpenaiAuth":false}"#))
        #expect(try !ready(#"{"account":null,"requiresOpenaiAuth":true}"#))
        for json in [
            #"{"account":{"type":"future"},"requiresOpenaiAuth":true}"#,
            #"{"account":{"type":42}}"#, #"{"account":{}}"#, #"{"requiresOpenaiAuth":true}"#,
            #"{"account":null,"requiresOpenaiAuth":0}"#, #"{"account":null,"requiresOpenaiAuth":1}"#,
            #"{"requiresOpenaiAuth":"false"}"#
        ] {
            #expect(throws: CodexHarness.Problem.self) { try ready(json) }
        }
    }

    @Test func providerAuthIsNotGuessed() throws {
        #expect(try CodexHarness.accountReady(["requiresOpenaiAuth": false]))
        #expect(try CodexHarness.accountReady(["account": ["type": "chatgpt"]]))
        #expect(try !CodexHarness.accountReady(["requiresOpenaiAuth": true, "account": NSNull()]))
        #expect(throws: CodexHarness.Problem.self) { try CodexHarness.accountReady([:]) }
        #expect(try MuseHarness.accountReady("accountLogin", usingKey: false))
        for state in ["envKey", "apiKey"] {
            #expect(try MuseHarness.accountReady(state, usingKey: true))
            #expect(throws: MuseHarness.Problem.self) { try MuseHarness.accountReady(state, usingKey: false) }
        }
        #expect(try !MuseHarness.accountReady("loggedOut", usingKey: false))
        #expect(throws: MuseHarness.Problem.self) { try MuseHarness.accountReady(nil, usingKey: false) }
        #expect(throws: MuseHarness.Problem.self) { try MuseHarness.accountReady("accountLogin", usingKey: true) }
    }

    @Test func coalescesOnlyOutstandingEquivalentReads() {
        let probes = LaunchProbes()
        let key = LaunchProbes.Key(engine: .pi, revision: 1, runtime: nil)
        let newer = LaunchProbes.Key(engine: .pi, revision: 2, runtime: nil)
        let replies = OSAllocatedUnfairLock(initialState: [LaunchProbes.Answer]())
        let reply: LaunchProbes.Reply = { value in replies.withLock { $0.append(value) } }
        let first = LaunchProbes.Waiter(probes), second = LaunchProbes.Waiter(probes)
        #expect(first.join(key, reply: reply))
        #expect(!LaunchProbes.Waiter(probes).join(key, reply: reply))
        #expect(second.join(newer, reply: reply))
        first.finish(with: .failure(.checking))
        second.finish(with: .success([]))
        #expect(replies.withLock { $0 } == [.failure(.checking), .failure(.checking), .success([])])
        let fresh = LaunchProbes.Waiter(probes)
        #expect(fresh.join(newer, reply: reply), "completed authorization isn't cached")
        fresh.finish(with: .failure(.noModels))
        #expect(replies.withLock { $0.last } == .failure(.noModels))
    }

    @Test func piKeyRequiresBothAuthStampAndCatalog() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let setup = PiSetup(engine: .missing(app: dir), home: dir.appendingPathComponent("pi"), userHome: dir.path)
        let offer = HarnessOffer(pi: setup)
        let base = LaunchProbes.Key(engine: .pi, revision: offer.revision(of: .pi), runtime: nil,
                                    auth: FileStamp(offer.piAuthFile), catalog: offer.piCatalog.launchIdentity)
        #expect(base.current(on: offer))
        let decoy = dir.appendingPathComponent("decoy")
        try Data("x".utf8).write(to: decoy)
        var wrongAuth = base
        wrongAuth.auth = FileStamp(decoy)
        #expect(!wrongAuth.current(on: offer))
        var wrongCatalog = base
        wrongCatalog.catalog = PiModelCatalog.LaunchIdentity(generation: -1, version: nil, inputs: [], settings: nil)
        #expect(!wrongCatalog.current(on: offer))
        var missingCatalog = base
        missingCatalog.catalog = nil
        #expect(!missingCatalog.current(on: offer))
    }

    @Test func admissionAuthorityIsTheRevisionThatProducedTheSelection() async throws {
        let nowhere = URL(fileURLWithPath: "/nonexistent/launch-readiness")
        let offer = HarnessOffer(pi: PiSetup(engine: .missing(app: nowhere), home: nowhere))
        let source = offer.launchSource(.pi, compatible: true, read: {
            ModelListing(models: ["local/x"], defaultModel: nil)
        })
        let snapshot = await LaunchSource.snapshot([source])
        let resolution = try snapshot.inventory.resolve("pi:local/x")
        let key = try #require(snapshot.keys[resolution.choice.engine])
        #expect(key.current(on: offer) && resolution.thinking == nil)
        offer.invalidate(.pi)
        #expect(!key.current(on: offer))
        let fresh = await LaunchSource.snapshot([source])
        #expect(fresh.keys[.pi] != key)
    }

    @Test func invalidatedDuringReadIsNotReady() async {
        let nowhere = URL(fileURLWithPath: "/nonexistent/launch-readiness")
        let offer = HarnessOffer(pi: PiSetup(engine: .missing(app: nowhere), home: nowhere))
        let source = offer.launchSource(.pi, compatible: true, read: {
            offer.invalidate(.pi)
            return ModelListing(models: ["local/x"], defaultModel: nil)
        })
        let result = await LaunchSource.inventory([source])
        #expect(result.choices.isEmpty && result.problems[.pi] == .checking)
    }

    /// Hold the flight open without blocking a thread or starting a real harness.
    private struct Gate: Sendable {
        let offer: HarnessOffer
        let key: LaunchProbes.Key
        let leader: LaunchProbes.Waiter

        init(_ offer: HarnessOffer, _ engine: AgentEngine) {
            self.offer = offer
            key = LaunchProbes.Key(engine: engine, revision: offer.revision(of: engine), runtime: nil,
                                   auth: engine == .pi ? FileStamp(offer.piAuthFile) : nil,
                                   catalog: engine == .pi ? offer.piCatalog.launchIdentity : nil)
            leader = LaunchProbes.Waiter(offer.launchProbes)
            #expect(leader.join(key) { _ in })
        }

        var source: LaunchSource {
            offer.launchSource(key.engine, compatible: true, read: {
                Issue.record("Expected to join the held probe")
                throw LaunchInventory.Problem.checking
            })
        }

        func waitForCallers(_ count: Int) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while offer.launchProbes.waiterCount(key) < count + 1 {
                try #require(ContinuousClock.now < deadline)
                await Task.yield()
            }
        }

        func release() {
            leader.finish(with: .success([.init(engine: key.engine, model: "local/x", levels: nil)]))
        }
    }

    @Test(arguments: ["auth.json", "models.json", "models-store.json", "settings.json", "invalidate"])
    func piChangesAfterAnswerWhileAnotherHarnessIsPending(change: String) async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let auth = home.appendingPathComponent(change == "invalidate" ? "auth.json" : change)
        try Data(#"{"fixture":"first"}"#.utf8).write(to: auth)
        let date = Date(timeIntervalSince1970: 123456)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: auth.path)
        let setup = PiSetup(engine: .missing(app: home), home: home, userHome: home.path)
        let offer = HarnessOffer(pi: setup)
        let local = AgentEngine(rawValue: "local")
        _ = offer.set(["local": true])
        let pi = Gate(offer, .pi)
        let other = Gate(offer, local)
        let task = Task { await LaunchSource.inventory([pi.source, other.source]) }
        try await pi.waitForCallers(1)
        try await other.waitForCallers(1)
        pi.release()
        if change == "invalidate" {
            setup.catalog.invalidate()
        } else {
            try Data(#"{"fixture":"other"}"#.utf8).write(to: auth, options: .atomic)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: auth.path)
        }
        other.release()
        let result = await task.value
        #expect(result.choices.map(\.engine) == [local])
        #expect(throws: LaunchInventory.Problem.checking) { try result.resolve("pi:local/x") }
        #expect(throws: LaunchInventory.Problem.checking) { try result.resolve("local/x") }
    }

    @Test(arguments: ["create", "update", "replace", "invalidate", "invalidateWhilePreparing", "changeAccountWhilePreparing", "metadataError", "lateMetadataError"])
    func preparedFlightFencesActualProbe(scenario: String) async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let setup = PiSetup(engine: .missing(app: home), home: home, userHome: home.path)
        let settings = setup.files.settings
        if scenario == "update" { try Data("{}".utf8).write(to: settings) }
        let fail = OSAllocatedUnfairLock(initialState: scenario == "metadataError")
        let duringRPC = OSAllocatedUnfairLock(initialState: Optional<@Sendable () -> Void>.none)
        let duringPreparation = OSAllocatedUnfairLock(initialState: Optional<@Sendable () -> Void>.none)
        let catalog = PiModelCatalog(home: setup.files, timeout: 1, environment: [:], metadata: { url in
            if url.lastPathComponent == "models.json", fail.withLock({ $0 }) {
                throw POSIXError(.EIO)
            }
            return try PiModelCatalog.FileIdentity.read(url)
        }, rpc: {
            #expect(scenario != "metadataError" && scenario != "invalidateWhilePreparing" && scenario != "changeAccountWhilePreparing")
            #expect(FileManager.default.fileExists(atPath: settings.path))
            switch scenario {
            case "replace":
                do { try Data("{}".utf8).write(to: settings, options: .atomic) }
                catch { Issue.record(error) }
            case "invalidate": duringRPC.withLock { $0?() }
            case "lateMetadataError": fail.withLock { $0 = true }
            default: break
            }
            return Self.piReply
        }, ready: {
            do {
                try Data(#"{"fixture":true}"#.utf8).write(to: settings, options: .atomic)
                if scenario == "changeAccountWhilePreparing" {
                    try Data("{}".utf8).write(to: home.appendingPathComponent("auth.json"))
                }
                duringPreparation.withLock { $0?() }
                return true
            } catch { return false }
        })
        if scenario == "invalidateWhilePreparing" {
            duringPreparation.withLock { $0 = { [weak catalog] in catalog?.invalidate() } }
        }
        if scenario == "invalidate" {
            duringRPC.withLock { $0 = { [weak catalog] in catalog?.invalidate() } }
        }
        let source = LaunchSource(engine: .pi, host: HarnessOffer(pi: setup), piForLaunch: catalog)
        let result = await LaunchSource.inventory([source])
        if scenario == "create" || scenario == "update" {
            #expect(try result.resolve("pi:local/x").choice.engine == .pi)
        } else {
            #expect(result.choices.isEmpty && result.problems[.pi] == .checking)
        }
    }

    private static let piReply = #"{"type":"response","id":"shepherd-models","command":"get_available_models","success":true,"data":{"models":[{"provider":"local","id":"x","reasoning":true}]}}"#

    @Test(arguments: [true, false], ["auth.json", "models.json"])
    func transientPiAccountFailsBothWaiters(beforeRPC: Bool, file: String) async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let setup = PiSetup(engine: .missing(app: home), home: home, userHome: home.path)
        let input = home.appendingPathComponent(file)
        let offer = HarnessOffer(pi: setup)
        let local = AgentEngine(rawValue: "local")
        _ = offer.set(["local": true])
        let other = Gate(offer, local)
        defer { other.release() }
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let unblock = DispatchSemaphore(value: 0)
        defer { unblock.signal() }
        let catalog = PiModelCatalog(home: setup.files, timeout: 1, environment: [:], rpc: {
            let call = calls.withLock { $0 += 1; return $0 }
            if call == 1 {
                #expect(unblock.wait(timeout: .now() + 10) == .success)
            } else if !beforeRPC {
                do { try Data("{}".utf8).write(to: input) }
                catch { Issue.record(error) }
            }
            return Self.piReply
        }, ready: { true })
        let prepared = try #require(catalog.prepareLaunch())
        let key = LaunchProbes.Key(engine: .pi, revision: offer.revision(of: .pi), runtime: nil, catalog: prepared)
        let source = LaunchSource(engine: .pi, host: offer, piForLaunch: catalog)
        let deadline = ContinuousClock.now + .seconds(5)
        func waitUntil(_ done: () -> Bool) async throws {
            while !done() {
                try #require(ContinuousClock.now < deadline)
                await Task.yield()
            }
        }

        // An unrelated listing owns loading until both inventories join the prepared flight.
        DispatchQueue.global().async { _ = try? catalog.launchListing(expected: prepared) }
        try await waitUntil { calls.withLock { $0 == 1 } }
        let tasks = (0..<2).map { _ in Task { await LaunchSource.inventory([source, other.source]) } }
        try await other.waitForCallers(2)
        try await waitUntil { offer.launchProbes.waiterCount(key) == 2 }
        if beforeRPC { try Data("{}".utf8).write(to: input) }
        unblock.signal()
        try await waitUntil { offer.launchProbes.waiterCount(key) == 0 }
        #expect(calls.withLock { $0 } == (beforeRPC ? 1 : 2))

        // Restore the original identity before either inventory can assemble.
        try FileManager.default.removeItem(at: input)
        #expect(catalog.launchIdentity == prepared)
        other.release()
        for task in tasks {
            let result = await task.value
            #expect(result.choices.map(\.engine) == [local])
            #expect(result.problems[.pi] == .checking)
        }
    }

    @Test func preCancelledSkipsDiscovery() async {
        let result = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await LaunchSource.inventory([LaunchSource(engine: .pi, read: {
                Issue.record("Cancelled caller started a probe")
                throw LaunchInventory.Problem.noModels
            })])
        }.value
        #expect(result.choices.isEmpty && result.problems[.pi] == .checking)
    }

    @Test func cancelledWaiterReturnsBeforeSharedProbeFinishes() async throws {
        let nowhere = URL(fileURLWithPath: "/nonexistent/launch-readiness")
        let offer = HarnessOffer(pi: PiSetup(engine: .missing(app: nowhere), home: nowhere))
        let gate = Gate(offer, .pi)
        let cancelled = Task { await LaunchSource.inventory([gate.source]) }
        let survivor = Task { await LaunchSource.inventory([gate.source]) }
        try await gate.waitForCallers(2)
        cancelled.cancel()
        let rejected = await cancelled.value
        #expect(rejected.choices.isEmpty && rejected.problems[.pi] == .checking)
        gate.release()
        let ready = await survivor.value
        #expect(try ready.resolve("pi:local/x").choice.engine == .pi)
    }

    @Test func lastCancellationRetiresFlightAndLateAnswerCannotFinishRetry() async throws {
        let nowhere = URL(fileURLWithPath: "/nonexistent/launch-readiness")
        let offer = HarnessOffer(pi: PiSetup(engine: .missing(app: nowhere), home: nowhere))
        let old = Gate(offer, .pi)
        let last = Task { await LaunchSource.inventory([old.source]) }
        try await old.waitForCallers(1)
        old.leader.cancel()
        #expect(offer.launchProbes.waiterCount(old.key) == 1)
        last.cancel()
        #expect(await last.value.problems[.pi] == .checking)
        #expect(offer.launchProbes.waiterCount(old.key) == 0)

        let retry = Gate(offer, .pi)
        let waiting = Task { await LaunchSource.inventory([retry.source]) }
        try await retry.waitForCallers(1)
        old.leader.finish(with: .failure(.noModels))
        #expect(offer.launchProbes.waiterCount(retry.key) == 2)
        retry.release()
        #expect(await waiting.value.choices.map(\.model) == ["local/x"])
    }

    @Test func cancellationBeforeRegistrationDoesNotStartAnOrphan() {
        let probes = LaunchProbes()
        let key = LaunchProbes.Key(engine: .pi, revision: 0, runtime: nil)
        let waiter = LaunchProbes.Waiter(probes)
        waiter.cancel()
        let answers = OSAllocatedUnfairLock(initialState: [LaunchProbes.Answer]())
        #expect(!waiter.join(key) { result in answers.withLock { $0.append(result) } })
        #expect(answers.withLock { $0 } == [.failure(.checking)])
        #expect(probes.waiterCount(key) == 0)
    }

    @Test func freshProbeBypassesPickerAnswerButUsesSameCache() throws {
        let cache = AntigravityModelCache()
        let binary = URL(fileURLWithPath: "/nonexistent/launch-readiness/agy")
        let old = ModelListing(models: ["google/old"], defaultModel: nil)
        let current = ModelListing(models: ["google/new"], defaultModel: nil)
        #expect(try cache.models(binary: binary) { old } == old)
        #expect(try cache.models(binary: binary, fresh: true) { current } == current)
        #expect(try cache.models(binary: binary) { old } == current)
    }

    @Test func claudeOnlyOffersReportedModelsAndLevels() throws {
        let rows: [[String: Any]] = [
            ["value": "default", "resolvedModel": "claude-opus-5-6"],
            ["value": "opus", "resolvedModel": "claude-opus-5-6", "displayName": "Opus", "supportedEffortLevels": ["low"]],
            ["value": "sonnet", "resolvedModel": "claude-sonnet-5-6"],
            ["value": "plain", "supportsEffort": false],
        ]
        let listing = ClaudeHarness.listing(ClaudeAccount.models(from: rows))
        let choices = try LaunchSource(engine: .claude, read: { listing }).probe().get()
        #expect(choices.map(\.model) == ["anthropic/claude-opus-5-6", "anthropic/claude-sonnet-5-6", "anthropic/plain"])
        #expect(choices.map(\.levels) == [[.low], nil, [.off]])
    }

    @Test func legacyPickerFallbackIsNotLaunchEvidence() throws {
        let data = Data(#"{"models":["legacy/model"],"defaultModel":"legacy/model"}"#.utf8)
        let legacy = try JSONDecoder().decode(ModelListing.self, from: data)
        #expect(legacy.offeredThinkingLevels(nil) == ThinkingLevel.supported(reasoning: true))
        #expect(legacy.launchThinking(.medium, model: nil) == .medium)
        let choices = try LaunchSource(engine: .pi, read: { legacy }).probe().get()
        #expect(choices.first?.levels == nil)
        #expect(throws: LaunchInventory.Problem.unknownThinking) {
            try LaunchInventory(choices: choices).resolve("legacy/model", thinking: .off)
        }
    }

    @Test func effortEvidenceSurvivesDiscoveryPickerWireAndLaunch() throws {
        let fixtures: [(AgentEngine, ModelListing)] = [
            (.codex, CodexHarness.listing([
                ["model": "future", "supportedReasoningEfforts": [["reasoningEffort": "ultra"]]],
                ["model": "missing"],
                ["model": "plain", "supportedReasoningEfforts": [[String: Any]]()],
                ["model": "mixed", "supportedReasoningEfforts": [["reasoningEffort": "ultra"], ["reasoningEffort": "high"]]],
            ])),
            (.muse, MuseHarness.listing([
                ["modelId": "future", "variants": ["ultra"]],
                ["modelId": "missing"],
                ["modelId": "plain", "variants": [String]()],
                ["modelId": "mixed", "variants": ["high", "ultra"]],
                ["modelId": "optional", "variants": ["none", "high", "ultra"]],
            ])),
            (.claude, ClaudeHarness.listing(ClaudeAccount.models(from: [
                ["value": "future", "supportsEffort": true, "supportedEffortLevels": ["ultra"]],
                ["value": "missing"],
                ["value": "plain", "supportsEffort": false],
                ["value": "mixed", "supportedEffortLevels": ["high", "ultra"]],
                ["value": "unspecified", "supportsEffort": true],
            ]))),
        ]
        for (engine, listing) in fixtures {
            let inventory = LaunchInventory(choices: try LaunchSource(engine: engine, read: { listing }).probe().get())
            var combined = ModelListing(models: [], defaultModel: nil)
            combined.add(listing, of: engine)
            let picker = combined.forNewThreads
            let reply = RemoteReply.models(id: 1, models: picker.models, defaultModel: picker.defaultModel,
                                           withoutThinking: picker.withoutThinking, thinkingLevels: picker.thinkingLevels)
            let decoded = try JSONDecoder().decode(RemoteReply.self, from: JSONEncoder().encode(reply))
            guard case let .models(_, ids, preferred, plain, levels, _, _, _, _, _, _, _, reason) = decoded else {
                Issue.record("Expected catalog"); return
            }
            #expect(reason == nil, "Missing effort metadata is not a Muse account failure")
            let remote = ModelListing(models: ids, defaultModel: preferred, withoutThinking: plain, thinkingLevels: levels, museEmptyReason: reason)
            #expect(ids.count == listing.models.count && ids.count >= 4)
            for id in ids {
                let expected: [ThinkingLevel]? = switch id.split(separator: "/").last {
                case "plain": [.off]
                case "mixed": [.high]
                case "optional": [.off, .high]
                default: nil
                }
                let offered = expected == [.off] ? [] : expected ?? []
                #expect(remote.offeredThinkingLevels(id) == offered)
                #expect(picker.offeredThinkingLevels(id) == offered)
                #expect(remote.launchThinking(.medium, model: id) == expected?.last)
                #expect(SessionServer.handOffLevel(.medium, model: id, listing: remote) == expected?.last)
                let omitted = try inventory.resolve(id)
                #expect(omitted.thinking == nil && omitted.choice.levels == expected)
                for level in ThinkingLevel.allCases {
                    if expected?.contains(level) == true {
                        #expect(try inventory.resolve(id, thinking: level).thinking == level)
                    } else {
                        let error: LaunchInventory.Problem = expected == nil ? .unknownThinking : .unsupportedThinking
                        #expect(throws: error) { try inventory.resolve(id, thinking: level) }
                    }
                }
                let selected = remote.launchThinking(.medium, model: id)
                let start = RemoteRequest.createAgent(id: 1, spaceID: SpaceID(rawValue: "test"), cwd: nil,
                                                      model: id, thinking: selected, initialPrompt: nil)
                let request = try JSONDecoder().decode(RemoteRequest.self, from: JSONEncoder().encode(start))
                guard case let .createAgent(_, space, _, model, thinking, _, _, _, _, _, _, _) = request else {
                    Issue.record("Expected start"); return
                }
                let config = NewAgentConfig(spaceID: space, workingDirectory: "/fixture", model: model,
                                            thinking: engine.launchThinking(thinking, inherited: .low))
                let agent = config.thread(id: AgentID(), in: ShepherdState(), defaultServiceTier: .standard).agent
                #expect(engine.launchThinking(agent.thinkingLevel, inherited: .low) == expected?.last)
            }
        }
        #expect(AgentEngine.pi.launchThinking(nil, inherited: .low) == .low)
    }

    @Test func authoritativePiOnly() throws {
        let failed = #"{"type":"response","id":"shepherd-models","command":"get_available_models","success":false}"#
        let empty = #"{"type":"response","id":"shepherd-models","command":"get_available_models","success":true,"data":{"models":[]}}"#
        #expect(PiModelCatalog.availableEntries(failed) == nil)
        #expect(PiModelCatalog.availableEntries("provider model\nlocal x") == nil)
        #expect(PiModelCatalog.availableEntries(empty) == [])
        let stale = LaunchSource(engine: .pi, read: {
            ModelListing(models: ["local/x"], defaultModel: "local/x", failedHarnesses: ["pi"])
        })
        #expect(stale.probe() == .failure(.checking))
    }

    @Test func signedOutTransientAndLocal() async throws {
        struct Unreadable: Error {}
        let local = AgentEngine(rawValue: "local")
        let result = await LaunchSource.inventory([
            LaunchSource(engine: .pi, read: { ModelListing(models: [], defaultModel: "offline/x") }),
            LaunchSource(engine: .codex, read: { throw Unreadable() }, providers: ["openai"]),
            LaunchSource(engine: local, read: {
                ModelListing(models: ["offline/x", "bad/y", "offline/x"], defaultModel: "bad/y", withoutThinking: ["offline/x"])
            }, accepts: { $0.hasPrefix("offline/") }),
        ])
        #expect(result.problems == [.pi: .noModels, .codex: .checking])
        #expect(try result.resolve("offline/x").choice.engine == local)
        #expect(throws: LaunchInventory.Problem.checking) { try result.resolve("openai/x") }
        #expect(result.choices.map(\.qualified) == ["local:offline/x"])
        #expect(try result.resolve("offline/x", engine: local, thinking: .off).choice.engine == local)
        #expect(throws: LaunchInventory.Problem.unsupportedThinking) { try result.resolve("local:offline/x", thinking: .low) }
        #expect(throws: LaunchInventory.Problem.noModels) { try result.resolve("pi:offline/x") }
    }

    @Test func nativeLevelsAreNeitherGuessedNorClamped() async throws {
        let inventory = await LaunchSource.inventory([
            LaunchSource(engine: .codex, read: {
                CodexHarness.listing([["model": "a", "supportedReasoningEfforts": [["reasoningEffort": "high"]]]])
            }),
            LaunchSource(engine: .antigravity, read: {
                ModelListing(models: ["google/current", "google/other"], defaultModel: "google/current",
                             thinkingLevels: ["google/current": ["low"]])
            }),
        ])
        #expect(try inventory.resolve("openai/a", thinking: .high).thinking == .high)
        #expect(throws: LaunchInventory.Problem.unsupportedThinking) { try inventory.resolve("openai/a", thinking: .off) }
        #expect(throws: LaunchInventory.Problem.unknownThinking) { try inventory.resolve("google/other", thinking: .low) }
        #expect(try inventory.resolve("google/other").choice.engine == .antigravity)
    }

    @Test func gatesBeforeReadingModels() async {
        let nowhere = URL(fileURLWithPath: "/nonexistent/launch-readiness")
        let offer = HarnessOffer(pi: PiSetup(engine: .missing(app: nowhere), home: nowhere))
        _ = offer.set(["pi": false, "muse": true])
        let inventory = await LaunchSource.inventory([AgentEngine.pi, .muse, .kestrel].map { id in
            offer.launchSource(id, compatible: id != .kestrel, read: {
                Issue.record("Unavailable harness must not probe accounts")
                return ModelListing(models: [], defaultModel: nil)
            })
        })
        #expect(inventory.choices.isEmpty)
        #expect(inventory.problems == [.pi: .disabled, .muse: .notInstalled, .kestrel: .incompatible])
    }
}
