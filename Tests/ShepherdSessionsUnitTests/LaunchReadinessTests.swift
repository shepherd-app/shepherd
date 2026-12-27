import Foundation
import os
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions

struct LaunchReadinessTests {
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
        #expect(choices.map(\.levels) == [[.off, .low], nil, [.off]])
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
            guard case let .models(_, ids, preferred, plain, levels, _, _, _, _, _, _, _) = decoded else {
                Issue.record("Expected catalog"); return
            }
            let remote = ModelListing(models: ids, defaultModel: preferred, withoutThinking: plain, thinkingLevels: levels)
            #expect(ids.count == listing.models.count && ids.count >= 4)
            for id in ids {
                let expected: [ThinkingLevel]? = switch id.split(separator: "/").last {
                case "plain": [.off]
                case "mixed": engine == .claude ? [.off, .high] : [.high]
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
