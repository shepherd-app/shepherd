import Testing
import ShepherdCore
@testable import ShepherdSessions

@Suite("Orchestrator fallbacks")
struct OrchestratorFallbacksTests {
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
        #expect(unknown?.description == "muse:meta/unknown is not an available model. Muse offers: muse:meta/muse-spark-1.3.")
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

    @Test func isLimitDetectsQuotaAndUsageExhaustionAcrossHarnesses() {
        // The production Antigravity notice.
        #expect(ProviderLimit.isLimit("Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 3h 12m."))
        #expect(ProviderLimit.isLimit("Codex reached your usage limit. Try again at 5:42 PM."))
        #expect(ProviderLimit.isLimit("Codex is being rate limited. Try again in 12 seconds."))
        #expect(ProviderLimit.isLimit("Claude Code couldn't finish this turn. Check the account and its usage limits in Settings."))
        #expect(ProviderLimit.isLimit(#"429 {"type":"error","error":{"type":"rate_limit_error","message":"This request would exceed your account's rate limit."}}"#))
        #expect(ProviderLimit.isLimit("RESOURCE_EXHAUSTED: quota exceeded for quota metric"))
        #expect(ProviderLimit.isLimit("Out of usage credits. Turn them on at claude.ai."))
    }

    @Test func isLimitIgnoresGenericHarnessFailures() {
        // A failure that names no limit must not move providers: only explicit limit signals fail over.
        #expect(!ProviderLimit.isLimit("Build failed in RemoteClient.swift."))
        #expect(!ProviderLimit.isLimit("Claude Code stopped unexpectedly. Retry to resume the conversation."))
        #expect(!ProviderLimit.isLimit("Antigravity couldn't finish the turn (error -32603)."))
        #expect(!ProviderLimit.isLimit("Muse Code could not finish the turn. Send your message again, or check your account in Settings."))
    }

    @Test func printedQuotaTriggersFailoverWhileWorkerProseDoesNot() {
        // Standalone provider notices: fail over.
        #expect(ProviderLimit.isQuotaExhaustion("Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 3h 12m."))
        #expect(ProviderLimit.isQuotaExhaustion("Individual quota reached."))
        #expect(ProviderLimit.isQuotaExhaustion("You've hit your usage limit. Try again later."))
        #expect(ProviderLimit.isQuotaExhaustion("You have exceeded your account quota."))
        #expect(ProviderLimit.isQuotaExhaustion("Rate limit exceeded. Resets in 40s."))
        #expect(ProviderLimit.isQuotaExhaustion("Usage limit reached. Try again tomorrow."))
        #expect(ProviderLimit.isQuotaExhaustion("Quota exceeded for quota metric 'GenerateRequests'"))
        #expect(ProviderLimit.isQuotaExhaustion("Error: RESOURCE_EXHAUSTED"))
        #expect(ProviderLimit.isQuotaExhaustion("Too many requests."))
        #expect(ProviderLimit.isQuotaExhaustion("Out of usage credits."))
        #expect(ProviderLimit.isQuotaExhaustion("Please upgrade your subscription to continue."))
        #expect(ProviderLimit.isQuotaExhaustion("Working on it...\nIndividual quota reached. Please upgrade your subscription to increase your limits. Resets in 1h."))
        // A worker's own prose: embedded, quoted, prefixed or first-person mentions are not the harness speaking.
        #expect(!ProviderLimit.isQuotaExhaustion("Fixed handling of Too Many Requests and added tests."))
        #expect(!ProviderLimit.isQuotaExhaustion("I hit the usage limit, so I stopped here."))
        #expect(!ProviderLimit.isQuotaExhaustion("I updated 429 files across 12 folders."))
        #expect(!ProviderLimit.isQuotaExhaustion("The S3 quota for this account is 100 buckets, and we're using 12."))
        #expect(!ProviderLimit.isQuotaExhaustion("I was rate limited by GitHub, so I waited a minute and retried."))
        #expect(!ProviderLimit.isQuotaExhaustion("Checked the usage limits dashboard; all green."))
        #expect(!ProviderLimit.isQuotaExhaustion("The error said \"quota reached\", so I retried."))
        #expect(!ProviderLimit.isQuotaExhaustion("\"Too many requests.\""))
        #expect(!ProviderLimit.isQuotaExhaustion("> quota reached\n> try again later"))
        #expect(!ProviderLimit.isQuotaExhaustion("Status: quota reached"))
        #expect(!ProviderLimit.isQuotaExhaustion("Done. The pull request is ready."))
        #expect(!ProviderLimit.isQuotaExhaustion(""))
        // Fenced quota examples in a successful report are the worker showing its work, not the harness failing.
        #expect(!ProviderLimit.isQuotaExhaustion("Fixed the handler. For example:\n```\nquota exceeded\n```\nAll covered."))
        #expect(!ProviderLimit.isQuotaExhaustion("~~~\nToo many requests.\n~~~\nRetried with backoff."))
        #expect(!ProviderLimit.isQuotaExhaustion("```quota exceeded```"))
        #expect(!ProviderLimit.isQuotaExhaustion("Notes:\n```\nIndividual quota reached."))
        // A notice outside the fence still counts.
        #expect(ProviderLimit.isQuotaExhaustion("```\nquota exceeded\n```\nIndividual quota reached. Please upgrade your subscription to increase your limits. Resets in 1h."))
    }

    @Test func onlyTerminalNoticesFailOver() {
        // A notice followed by success is not terminal: the turn went on fine.
        #expect(!ProviderLimit.isQuotaExhaustion("Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 3h 12m.\nAll done, the PR is up."))
        #expect(!ProviderLimit.isQuotaExhaustion("quota exceeded\nAll done, PR is up."))
        #expect(!ProviderLimit.isQuotaExhaustion("Too many requests.\nRetried with backoff and it went through."))
        #expect(!ProviderLimit.isQuotaExhaustion("The quota notice said:\n```\nquota exceeded\n```\nAll green now."))
        // The observed Antigravity notice still counts, whole or split across lines, at the end.
        #expect(ProviderLimit.isQuotaExhaustion("Individual quota reached.\nPlease upgrade your subscription to increase your limits.\nResets in 3h 12m."))
        #expect(ProviderLimit.isQuotaExhaustion("Working on it...\nIndividual quota reached. Please upgrade your subscription to increase your limits. Resets in 1h."))
    }

    @Test func canonicalTrimsAndNormalizesHarnessPrefix() {
        #expect(ProviderLimit.canonical("  antigravity:google/gemini-4-neon-high  ") == "antigravity:google/gemini-4-neon-high")
        #expect(ProviderLimit.canonical("Muse:meta/muse-spark-1.3") == "muse:meta/muse-spark-1.3")
        #expect(ProviderLimit.canonical("PI:anthropic/claude-sonnet") == "anthropic/claude-sonnet")
        #expect(ProviderLimit.canonical("anthropic/claude-sonnet") == "anthropic/claude-sonnet")
        #expect(ProviderLimit.canonical("muse:Meta/Mixed-Case") == "muse:Meta/Mixed-Case")
    }

    @Test func rejectedFallbacksNameWhatTheHarnessOffers() throws {
        let offered: Set<String> = ["muse:meta/muse-spark-1.3", "antigravity:google/gemini-4-neon-high"]
        #expect(try ProviderLimit.validatedFallbacks([" Muse:meta/muse-spark-1.3 "], available: offered) == ["muse:meta/muse-spark-1.3"])
        let unknown = #expect(throws: OrchestratorRefusal.self) {
            try ProviderLimit.validatedFallbacks(["antigravity:google/gemini-unknown"], available: offered)
        }
        #expect(unknown?.description == "antigravity:google/gemini-unknown is not an available model. Antigravity offers: antigravity:google/gemini-4-neon-high.")
    }
}
