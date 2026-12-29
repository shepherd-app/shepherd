import Testing
import ShepherdCore
@testable import ShepherdSessions

@Suite("Orchestrator fallbacks")
struct OrchestratorFallbacksTests {
    @Test func deliveryAuthorizationCannotBeReopenedByResume() throws {
        let fence = OrchestratorDeliveryFence()
        let lead = AgentID()
        let first = try #require(fence.permit(for: lead))
        let oldAuthorization = fence.authorization(for: first)
        #expect(oldAuthorization())

        fence.stop(lead)
        #expect(!oldAuthorization())
        #expect(fence.permit(for: lead) == nil)

        fence.resume(lead)
        #expect(!oldAuthorization(), "Stop → Resume must not revive an earlier queued send")
        let resumed = try #require(fence.permit(for: lead))
        #expect(fence.authorization(for: resumed)())
    }

    @Test func modelSwitchAuthorizationStaysClosedAcrossLeadChangesAndStopResume() throws {
        let fence = OrchestratorDeliveryFence()
        let lead = AgentID()
        let approved = ["muse:meta/muse-spark-1.3"]
        let first = try #require(fence.switchPermit(for: lead, workID: 4, model: approved[0], approved: approved))
        let authorization = fence.authorization(for: first)
        #expect(authorization())

        fence.beginLeadChange(lead)
        #expect(!authorization())
        #expect(fence.switchPermit(for: lead, workID: 4, model: approved[0], approved: approved) == nil)
        fence.endLeadChange(lead)
        #expect(!authorization(), "a candidate from before a committed lead change stays stale")

        let current = try #require(fence.switchPermit(for: lead, workID: 4, model: approved[0], approved: approved))
        let currentAuthorization = fence.authorization(for: current)
        fence.stop(lead)
        fence.resume(lead)
        #expect(!currentAuthorization(), "Stop → Resume cannot revive an in-flight switch")
    }

    @Test func completionSequenceIsScopedToTheLiveRPCLifetime() {
        let previous = OrchestratorTurnCompletionKey(rpcLifetime: "old", sequence: 12, completedAt: 40)
        let restarted = OrchestratorTurnCompletionKey(rpcLifetime: "new", sequence: 1, completedAt: 40)
        #expect(restarted.follows(previous), "the first lower sequence in a replacement RPC lifetime is new")
        #expect(!OrchestratorTurnCompletionKey(rpcLifetime: "new", sequence: 1, completedAt: 40).follows(restarted),
                "an identical completion within one RPC lifetime remains a duplicate")

        let stale = OrchestratorTurnCompletion(rpcLifetime: "old", turnSequence: 12, completedAt: 40,
                                               failure: nil, quotaExhaustion: true, assistantText: nil)
        let live = OrchestratorRPCIdentity(lifetime: "new", turnSequence: 1, completedAt: 40, running: false)
        #expect(!stale.matches(live), "a delayed callback from the retired RPC cannot act on the replacement")
        let current = OrchestratorTurnCompletion(rpcLifetime: "new", turnSequence: 1, completedAt: 40,
                                                 failure: nil, quotaExhaustion: false, assistantText: "done")
        #expect(current.matches(live))
    }

    @Test func quotaTextMustEndInARealNoticeAndUpgradeAloneDoesNotCount() {
        let notice = "Individual quota reached.\nPlease upgrade your subscription to increase your limits.\nResets in 2 hours."
        #expect(ProviderLimit.isQuotaExhaustion(notice))
        #expect(ProviderLimit.isQuotaExhaustion(notice), "identical notices on separate settled turns remain real notices")

        #expect(!ProviderLimit.isQuotaExhaustion("Please upgrade your subscription to increase your limits."))
        #expect(!ProviderLimit.isQuotaExhaustion("Individual quota reached. I retried and the PR is up."))
        #expect(!ProviderLimit.isQuotaExhaustion("I fixed handling of too many requests and added tests."))
        #expect(!ProviderLimit.isQuotaExhaustion("The request hit a quota limit, then succeeded."))
        #expect(!ProviderLimit.isQuotaExhaustion("```text\nIndividual quota reached.\n```\nFinished the task."))
        #expect(ProviderLimit.isQuotaExhaustion("429 resource_exhausted"))
        #expect(ProviderLimit.isLimit("out of usage credits"))
    }

    @Test func providerExtractsUnderlyingProviderAcrossEveryHarness() {
        #expect(ProviderLimit.provider("anthropic/claude-sonnet") == "anthropic")
        #expect(ProviderLimit.provider("pi:anthropic/claude-sonnet") == "anthropic")
        #expect(ProviderLimit.provider("claude:anthropic/claude-opus-4-6") == "anthropic")
        #expect(ProviderLimit.provider("kestrel:anthropic/claude-sonnet") == "anthropic")
        #expect(ProviderLimit.provider("muse:meta/muse-spark-1.3") == "meta")
        #expect(ProviderLimit.provider("antigravity:google/gemini-4-neon-high") == "google")
        #expect(ProviderLimit.provider("codex:openai/gpt-5.4") == "openai")
        #expect(ProviderLimit.provider("openrouter/vendor/model:free") == "openrouter")
        #expect(ProviderLimit.provider("Anthropic/Claude-Sonnet") == "anthropic")
    }

    @Test func validatedFallbacksAcceptsOfferedMultiHarnessModelsAndRejectsUnknownOrDisabled() throws {
        let offered: Set<String> = [
            "anthropic/claude-sonnet",
            "muse:meta/muse-spark-1.3",
            "antigravity:google/gemini-4-neon-high",
            "kestrel:anthropic/claude-sonnet",
            "claude:anthropic/claude-opus-4-6",
            "codex:openai/gpt-5.4",
        ]

        let accepted = try ProviderLimit.validatedFallbacks([
            "muse:meta/muse-spark-1.3",
            "antigravity:google/gemini-4-neon-high",
            "kestrel:anthropic/claude-sonnet",
            "claude:anthropic/claude-opus-4-6",
            "codex:openai/gpt-5.4",
            "pi:anthropic/claude-sonnet",
        ], available: offered)
        #expect(accepted == [
            "muse:meta/muse-spark-1.3",
            "antigravity:google/gemini-4-neon-high",
            "kestrel:anthropic/claude-sonnet",
            "claude:anthropic/claude-opus-4-6",
            "codex:openai/gpt-5.4",
            "anthropic/claude-sonnet",
        ])

        #expect(try ProviderLimit.validatedFallbacks([], available: offered).isEmpty)

        // Pi disabled: non-Pi models still validate while Pi models are rejected.
        let nonPiOnly: Set<String> = ["muse:meta/muse-spark-1.3", "antigravity:google/gemini-4-neon-high"]
        #expect(try ProviderLimit.validatedFallbacks(["muse:meta/muse-spark-1.3", "antigravity:google/gemini-4-neon-high"], available: nonPiOnly)
            == ["muse:meta/muse-spark-1.3", "antigravity:google/gemini-4-neon-high"])

        let piDisabled = #expect(throws: OrchestratorRefusal.self) {
            try ProviderLimit.validatedFallbacks(["anthropic/claude-sonnet"], available: nonPiOnly)
        }
        #expect(piDisabled?.description == "anthropic/claude-sonnet is not an available model.")

        let unknown = #expect(throws: OrchestratorRefusal.self) {
            try ProviderLimit.validatedFallbacks(["muse:meta/muse-spark-1.3", "muse:meta/unknown"], available: nonPiOnly)
        }
        #expect(unknown?.description == "muse:meta/unknown is not an available model.")
    }

    @Test func fallbacksSkipSameProviderAndUnavailableModelsAcrossHarnesses() {
        let available: Set<String> = [
            "anthropic/claude-sonnet",
            "claude:anthropic/claude-opus-4-6",
            "kestrel:anthropic/claude-sonnet",
            "muse:meta/muse-spark-1.3",
            "antigravity:google/gemini-4-neon-high",
        ]
        let approved = [
            "claude:anthropic/claude-opus-4-6",
            "kestrel:anthropic/claude-sonnet",
            "muse:meta/muse-spark-1.3",
            "antigravity:google/gemini-4-neon-high",
        ]

        // anthropic -> meta, then google (skipping anthropic on other harnesses)
        #expect(ProviderLimit.fallbacks(from: approved, off: "anthropic/claude-sonnet", available: available)
            == ["muse:meta/muse-spark-1.3", "antigravity:google/gemini-4-neon-high"])
        #expect(ProviderLimit.fallbacks(from: approved, off: "claude:anthropic/claude-opus-4-6", available: available)
            == ["muse:meta/muse-spark-1.3", "antigravity:google/gemini-4-neon-high"])

        // google -> meta (skipping google, picking first different available provider)
        #expect(ProviderLimit.fallbacks(
            from: ["antigravity:google/gemini-4-neon-high", "muse:meta/muse-spark-1.3"],
            off: "antigravity:google/gemini-4-neon-high",
            available: available) == ["muse:meta/muse-spark-1.3"])

        // meta -> google (skipping meta, picking google)
        #expect(ProviderLimit.fallbacks(
            from: ["muse:meta/muse-spark-1.3", "antigravity:google/gemini-4-neon-high"],
            off: "muse:meta/muse-spark-1.3",
            available: available) == ["antigravity:google/gemini-4-neon-high"])

        // Unavailable model (e.g., Muse disabled after fallbacks were saved) is skipped for the next available provider.
        let withoutMuse = available.subtracting(["muse:meta/muse-spark-1.3"])
        #expect(ProviderLimit.fallbacks(from: approved, off: "anthropic/claude-sonnet", available: withoutMuse)
            == ["antigravity:google/gemini-4-neon-high"])

        // When no available fallback on another provider remains, returns empty.
        let onlyAnthropic: Set<String> = ["anthropic/claude-sonnet", "claude:anthropic/claude-opus-4-6"]
        #expect(ProviderLimit.fallbacks(from: approved, off: "anthropic/claude-sonnet", available: onlyAnthropic).isEmpty)
    }
}
