import Foundation
import os
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions

struct LaunchReadinessTests {
    @Test func modelRefusalOnlyQuotesSafeRelevantIDs() {
        let choices = ["other/a", "google/a", "google/b", "google/c", "google/neon", "google/neon?token=hidden"].map {
            LaunchInventory.Choice(engine: .pi, model: $0, levels: nil)
        }
        let inventory = LaunchInventory(choices: choices + [.init(engine: .kestrel, model: "google/neon-high", levels: nil)])
        let refusal = inventory.modelRefusal("google/neon-high", engine: .pi, name: "Pi")
        #expect(refusal.message == "Pi doesn’t offer google/neon-high. Available IDs include pi:google/neon, pi:google/a, pi:google/b.")
        #expect(refusal.cause?.reason == .modelGone)
        let unsafe = inventory.modelRefusal("google/neon?token=hidden", engine: .pi, name: "Pi")
        #expect(!unsafe.message.contains("hidden"))
        #expect(unsafe.cause?.model == nil)
    }

    @Test func harnessThinkingDoesNotInheritHostDefaultsAndKeepsExplicitOff() {
        for engine in [AgentEngine.codex, .muse, .claude] {
            #expect(engine.launchThinking(nil, inherited: .high) == nil)
            #expect(engine.launchThinking(.off, inherited: .high) == .off)
            #expect(engine.launchThinking(.low, inherited: .high) == .low)
        }
        #expect(AgentEngine.pi.launchThinking(nil, inherited: .high) == .high)
        #expect(AgentEngine.kestrel.launchThinking(nil, inherited: .medium) == .medium)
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
        #expect(probes.join(key, reply: reply))
        #expect(!probes.join(key, reply: reply))
        #expect(probes.join(newer, reply: reply))
        probes.finish(key, with: .failure(.checking))
        probes.finish(newer, with: .success([]))
        #expect(replies.withLock { $0 } == [.failure(.checking), .failure(.checking), .success([])])
        #expect(probes.join(newer, reply: reply), "completed authorization isn't cached")
        probes.finish(newer, with: .failure(.noModels))
        #expect(replies.withLock { $0.last } == .failure(.noModels))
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

    @Test func emptyOrUnrecognizedThinkingLevelsAreUnknownUnlessModelIsPlain() throws {
        let choices = try LaunchSource(engine: .muse, read: {
            ModelListing(models: ["muse/empty", "muse/future", "muse/plain", "muse/known"], defaultModel: nil,
                         withoutThinking: ["muse/plain"],
                         thinkingLevels: ["muse/empty": [], "muse/future": ["ultra"],
                                          "muse/plain": [], "muse/known": ["high"]])
        }).probe().get()
        let inventory = LaunchInventory(choices: choices)

        #expect(choices.map(\.levels) == [nil, nil, [.off], [.high]])
        #expect(try inventory.resolve("muse/empty").thinking == nil)
        #expect(throws: LaunchInventory.Problem.unknownThinking) {
            try inventory.resolve("muse/future", thinking: .low)
        }
        #expect(try inventory.resolve("muse/plain", thinking: .off).thinking == .off)
        #expect(throws: LaunchInventory.Problem.unsupportedThinking) {
            try inventory.resolve("muse/plain", thinking: .low)
        }
        #expect(throws: LaunchInventory.Problem.unsupportedThinking) {
            try inventory.resolve("muse/known", thinking: .off)
        }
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

    @Test(arguments: ["create", "update", "firstBoot", "replace", "invalidate", "invalidateWhilePreparing", "changeAccountWhilePreparing", "metadataError", "lateMetadataError"])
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
                    try Data(#"{"token":"another-account"}"#.utf8).write(to: home.appendingPathComponent("auth.json"))
                }
                if scenario == "firstBoot" {
                    for name in ["auth.json", "models-store.json"] {
                        try Data("{}".utf8).write(to: home.appendingPathComponent(name))
                    }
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
        var source = HarnessOffer(pi: setup).launchSource(.pi, compatible: true, read: { try catalog.launchListing() })
        source.piForLaunch = catalog
        let result = await LaunchSource.inventory([source])
        if scenario == "create" || scenario == "update" || scenario == "firstBoot" {
            #expect(try result.resolve("pi:local/x").choice.engine == .pi)
        } else {
            #expect(result.choices.isEmpty && result.problems[.pi] == .checking)
        }
    }

    private static let piReply = #"{"type":"response","id":"shepherd-models","command":"get_available_models","success":true,"data":{"models":[{"provider":"local","id":"x","reasoning":true}]}}"#

    private static func waitFor(_ semaphore: DispatchSemaphore) {
        DispatchQueue.global().sync { semaphore.wait() }
    }

    /// A waiter canceled during slow discovery is released at once, while its
    /// coalesced peer still gets the flight's answer from the single probe.
    @Test(.timeLimit(.minutes(1))) func canceledWaiterReleasesPromptlyAndPeerSurvives() async throws {
        let nowhere = URL(fileURLWithPath: "/nonexistent/launch-cancel")
        let offer = HarnessOffer(pi: PiSetup(engine: .missing(app: nowhere), home: nowhere))
        _ = offer.set(["kestrel": true])
        let gate = DispatchSemaphore(value: 0)
        let entered = DispatchSemaphore(value: 0)
        let joined = DispatchSemaphore(value: 0)
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let leadership = OSAllocatedUnfairLock(initialState: [Bool]())
        offer.launchProbes.didJoinForTests = { leads in
            leadership.withLock { $0.append(leads) }
            joined.signal()
        }
        let source = offer.launchSource(.kestrel, compatible: true, read: {
            reads.withLock { $0 += 1 }
            entered.signal()
            gate.wait()
            return ModelListing(models: ["fx/fx"], defaultModel: "fx/fx")
        })
        let a = Task { try await LaunchSource.snapshot([source]) }
        Self.waitFor(joined)
        Self.waitFor(entered)
        let b = Task { try await LaunchSource.snapshot([source]) }
        Self.waitFor(joined)
        #expect(leadership.withLock { $0 } == [true, false])
        a.cancel()
        await #expect(throws: CancellationError.self) { try await a.value }
        // The gate never opened: A was released promptly, and B peered (no second probe).
        #expect(reads.withLock { $0 } == 1)
        gate.signal()
        gate.signal()
        let answer = try await b.value
        #expect(answer.inventory.choices.map(\.model) == ["fx/fx"])
        #expect(answer.keys[.kestrel] != nil)
        #expect(reads.withLock { $0 } == 1)
    }

    /// A carried admission (a move's install proof and model-check authority) passes unchanged, and fails closed when
    /// the transcript or the authority changed: the start is refused instead of running under another account or file.
    @Test func carriedAdmissionFailsClosedOnChangedTranscriptOrAuthority() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let setup = PiSetup(engine: .missing(app: dir), home: dir.appendingPathComponent("pi"), userHome: dir.path)
        let offer = HarnessOffer(pi: setup)
        let key = LaunchProbes.Key(engine: .pi, revision: offer.revision(of: .pi), runtime: nil,
                                   auth: FileStamp(offer.piAuthFile), catalog: offer.piCatalog.launchIdentity)
        let file = dir.appendingPathComponent("session.jsonl")
        try Data("installed transcript".utf8).write(to: file)
        let proof = try #require(FileStamp(file).map { PiResume(file: file, stamp: $0) })
        // Valid control: the install's own bytes under the check's own authority pass.
        try LaunchFence.checkAuthority(key: key, resume: proof, kestrelResume: nil, offer: offer)
        // The transcript changed after the install: refused.
        try Data("installed transcript, edited".utf8).write(to: file, options: .atomic)
        #expect(throws: AgentStartFailure.self) { try LaunchFence.checkAuthority(key: key, resume: proof, kestrelResume: nil, offer: offer) }
        // The authority changed after the check (fresh proof, so only the key is stale): refused.
        let restamped = try #require(FileStamp(file).map { PiResume(file: file, stamp: $0) })
        try LaunchFence.checkAuthority(key: key, resume: restamped, kestrelResume: nil, offer: offer)
        var staleAuthority = key
        staleAuthority.catalog = PiModelCatalog.LaunchIdentity(generation: -1, version: nil, inputs: [], settings: nil)
        #expect(throws: AgentStartFailure.self) { try LaunchFence.checkAuthority(key: staleAuthority, resume: restamped, kestrelResume: nil, offer: offer) }
    }
}
