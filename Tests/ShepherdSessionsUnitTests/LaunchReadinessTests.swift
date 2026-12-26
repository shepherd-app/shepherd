import Foundation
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
        for state in ["accountLogin", "envKey", "apiKey"] { #expect(try MuseHarness.accountReady(state)) }
        #expect(try !MuseHarness.accountReady("loggedOut"))
        #expect(throws: MuseHarness.Problem.self) { try MuseHarness.accountReady(nil) }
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
