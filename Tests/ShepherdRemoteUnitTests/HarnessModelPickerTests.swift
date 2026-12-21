import Foundation
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdRemote
import Testing

@Suite("The model picker's harness rail")
struct HarnessModelPickerTests {
    typealias Picker = HarnessModelPicker

    /// New thread's listing where Kestrel is on beside pi: pi's bare, Kestrel's led by its id.
    private let listing = ModelListing(
        models: ["anthropic/claude-opus-5", "openrouter/anthropic/claude-opus-5"], defaultModel: "anthropic/claude-opus-5",
        serviceTiers: ["kestrel:openai-codex/gpt-6": ["standard", "fast"]],
        contexts: ["anthropic/claude-opus-5": "200K", "kestrel:openai-codex/gpt-6": "400K"],
        newThreadModels: ["anthropic/claude-opus-5", "openrouter/anthropic/claude-opus-5", "kestrel:openai-codex/gpt-6",
                          "kestrel:openai-codex/gpt-6-mini", "kestrel:anthropic/claude-opus-5"])

    private var picker: Picker { Picker(listing: listing.forNewThreads) }

    @Test func theRailIsRecentThenEachHarnessPiFirst() {
        #expect(picker.rail().map(\.title) == ["Recent", "Pi", "Kestrel"])
        #expect(picker.rail().allSatisfy { $0.count == nil && !$0.signIn && !$0.locked })
    }

    @Test func itOpensOnTheCurrentModelsHarness() {
        #expect(picker.openingTab(current: "kestrel:openai-codex/gpt-6") == .harness(.kestrel))
        #expect(picker.openingTab(current: "anthropic/claude-opus-5") == .harness(.pi))
        #expect(picker.openingTab(current: nil) == .harness(.pi))
    }

    @Test func aHarnessListsItsModelsByProviderWithContextAndFast() {
        let sections = picker.sections(tab: .harness(.kestrel), current: "kestrel:openai-codex/gpt-6")
        #expect(sections.map(\.title) == ["OpenAI", "Anthropic"])
        let gpt = try? #require(sections.first?.rows.first)
        #expect(gpt?.title == "gpt-6" && gpt?.context == "400K" && gpt?.fast == true && gpt?.isCurrent == true)
        #expect(sections.first?.rows.last?.fast == false)
    }

    @Test func aSearchSpansEveryHarnessAndCountsEach() {
        let sections = picker.sections(tab: .harness(.kestrel), query: "opus", current: nil)
        #expect(sections.map(\.title) == ["Pi · Anthropic", "Pi · OpenRouter", "Kestrel · Anthropic"])
        #expect(sections[1].rows.map(\.title) == ["claude-opus-5"] || sections[1].rows.map(\.title) == ["anthropic/claude-opus-5"])
        #expect(picker.rail(query: "opus").map(\.count) == [nil, 2, 1])
        #expect(picker.rail(query: "claude op").map(\.count) == [nil, 2, 1], "each word typed matches on its own")
    }

    @Test func recentCoversEveryHarnessNewestFirst() {
        let recent = ["kestrel:openai-codex/gpt-6", "gone/model", "anthropic/claude-opus-5"]
        let sections = picker.sections(tab: .recent, recent: recent, current: nil)
        #expect(sections.map(\.title) == ["Kestrel · OpenAI", "Pi · Anthropic"])
        #expect(sections.flatMap(\.rows).map(\.id) == ["kestrel:openai-codex/gpt-6", "anthropic/claude-opus-5"], "one no longer offered is left out")
    }

    @Test func aHarnessOnWithNothingSignedInSaysSignIn() {
        let alone = Picker(listing: ModelListing(models: ["anthropic/claude-opus-5"], defaultModel: nil),
                           on: [.init(.pi), .init(id: .kestrel, name: "Kestrel")])
        #expect(alone.rail().map(\.signIn) == [false, false, true])
        #expect(alone.sections(tab: .harness(.kestrel), current: nil).isEmpty)
        #expect(Picker.emptyTitle("Kestrel") == "Nothing signed in for Kestrel")
        #expect(Picker.settingsTitle("Kestrel") == "Open Settings ▸ Kestrel")
    }

    @Test func anExistingThreadKeepsToItsOwnHarness() {
        let locked = Picker(listing: listing.everyHarness, lockedTo: .pi)
        let rail = locked.rail(query: "opus")
        #expect(rail.map(\.locked) == [false, false, true])
        #expect(rail.last?.help == "Start a new thread to use Kestrel")
        #expect(rail.map(\.count) == [nil, 2, nil])
        #expect(locked.sections(tab: .harness(.pi), query: "opus", current: nil).map(\.title) == ["Anthropic", "OpenRouter"],
                "search covers its own harness, so no harness names")
        #expect(locked.sections(tab: .recent, recent: ["kestrel:openai-codex/gpt-6"], current: nil).isEmpty)
        #expect(locked.openingTab(current: "kestrel:openai-codex/gpt-6") == .harness(.pi))
        #expect(locked.tabs == [.recent, .harness(.pi)], "←/→ skip the dimmed harness")
        #expect(locked.tab(from: .harness(.pi), by: 1) == .harness(.pi))
    }

    @Test func aThreadOnAnotherHarnessSwitchesAmongItsOwnModelsAsItKnowsThem() {
        let own = listing.models(of: .kestrel)
        #expect(own.models == ["openai-codex/gpt-6", "openai-codex/gpt-6-mini", "anthropic/claude-opus-5"])
        #expect(own.contexts?["openai-codex/gpt-6"] == "400K")
        #expect(own.offeredServiceTiers("openai-codex/gpt-6") == [.standard, .fast])
        #expect(listing.models(of: .pi) == listing)
        #expect(listing.everyHarness.models.count == 5)
    }
}
