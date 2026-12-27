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
        #expect(picker.rail().allSatisfy { $0.count == nil && !$0.signIn })
    }

    @Test func claudeCodeKeepsItsOwnModelAndSettingsDestination() {
        let model = "anthropic/claude-sonnet"
        let id = AgentEngine.claude.qualified(model)
        let picker = Picker(entries: [.init(id: model), .init(id: id)])
        #expect(picker.rail().map(\.title) == ["Recent", "Pi", "Claude Code"])
        #expect(picker.openingTab(current: id) == .harness(.claude))
        let recent = picker.sections(tab: .recent, recent: [id, model], current: id)
        #expect(recent.map(\.title) == ["Claude Code · Anthropic", "Pi · Anthropic"])
        #expect(recent.first?.rows.first?.id == id)
        #expect(ClientHostConfig.Page.accounts(for: .claude) == .claude)
    }

    @Test func olderHostEmptyMuseRailHasNoSignInGlyphOrAccessibilityHint() throws {
        let wire = Data(#"{"models":[],"newThreadModels":[],"enabledHarnesses":["muse"]}"#.utf8)
        let listing = try JSONDecoder().decode(ModelListing.self, from: wire)
        let picker = Picker(listing: listing.forNewThreads)
        for query in ["", "spark"] {
            let item = try #require(picker.rail(query: query).first { $0.tab == .harness(.muse) })
            #expect(!item.signIn)
        }
    }

    @Test func museAppearsOnlyWhenOfferedAndKeepsItsModelIdentity() {
        #expect(!picker.tabs.contains(.harness(.muse)))
        var remote = ModelListing(models: [], defaultModel: nil, newThreadModels: [], enabledHarnesses: ["muse"])
        let unknown = Picker(listing: remote.forNewThreads)
        #expect(unknown.rail().map(\.title) == ["Recent", "Muse Code"])
        #expect(unknown.rail().last?.signIn == false)
        #expect(unknown.emptyWords(.muse).title == "No Muse Code models available")
        remote.museEmptyReason = .rejected
        let refused = Picker(listing: remote.forNewThreads)
        #expect(refused.emptyWords(.muse).title == "Meta rejected the credential")
        #expect(refused.rail().last?.signIn == false)
        remote.museEmptyReason = .loggedOut
        let empty = Picker(listing: remote.forNewThreads)
        #expect(empty.rail().last?.signIn == true)
        #expect(empty.emptyWords(.muse).title == "Nothing signed in for Muse Code")
        remote.museEmptyReason = nil
        let unread = Picker(entries: [], on: [.init(.muse)], failed: [.muse])
        #expect(unread.failedToLoad(.muse) && unread.rail().last?.signIn == false)
        let id = "muse:meta/fixture"
        remote.newThreadModels = [id]
        let offered = Picker(listing: remote.forNewThreads)
        #expect(offered.openingTab(current: id) == .harness(.muse))
        #expect(offered.sections(tab: .harness(.muse), current: id).first?.rows.first?.id == id)
    }

    @Test func antigravityIsNamedAndAsksForASignIn() {
        let listing = ModelListing(models: [], defaultModel: nil, newThreadModels: [], enabledHarnesses: ["antigravity"])
        let empty = Picker(listing: listing.forNewThreads)
        #expect(empty.rail().map(\.title) == ["Recent", "Antigravity"])
        #expect(empty.rail().last?.signIn == true)
        #expect(Picker.emptyMessage(.antigravity, name: "Antigravity") == "Sign in to use Antigravity models here.")
    }

    /// Its list not read is not a sign-in: the rail and the page don't ask for one.
    @Test func aHarnessWhoseListFailedIsNotSignedOut() {
        var listing = ModelListing(models: ["acme/pi"], defaultModel: nil, newThreadModels: ["acme/pi"],
                                   enabledHarnesses: ["pi", "kestrel", "antigravity"], failedHarnesses: ["antigravity"])
        let picker = Picker(listing: listing.forNewThreads)
        #expect(picker.failedToLoad(.antigravity) && !picker.failedToLoad(.kestrel) && !picker.failedToLoad(.pi))
        #expect(picker.rail().map(\.signIn) == [false, false, true, false], "Kestrel has nothing signed in")
        #expect(picker.withoutHarness(.kestrel).failedToLoad(.antigravity))
        #expect(!picker.withoutHarness(.antigravity).failedToLoad(.antigravity))
        #expect(Picker.failedMessage == "Couldn't load models" && Picker.retryTitle == "Try again")
        // Models it does have are shown, whatever failed.
        listing.newThreadModels = ["acme/pi", "antigravity:google/gemini-pro"]
        #expect(!Picker(listing: listing.forNewThreads).failedToLoad(.antigravity))
        #expect(Picker(listing: listing.forNewThreads).failedBeside(.antigravity) && !picker.failedBeside(.antigravity))
        #expect(!Picker(listing: listing.forNewThreads).failedBeside(.pi))
    }

    /// Subagent, title and picture fields hide Antigravity with this on every client.
    @Test func aPickerWithoutAHarnessOffersNoneOfItsModels() {
        let listing = ModelListing(models: [], defaultModel: nil, newThreadModels: ["antigravity:google/gemini-pro", "kestrel:openai/gpt"],
                                   enabledHarnesses: ["antigravity", "kestrel"])
        let left = Picker(listing: listing.forNewThreads).withoutHarness(.antigravity)
        #expect(left.tabs == [.recent, .harness(.kestrel)])
        #expect(left.sections(tab: .recent, query: "gemini", current: nil).isEmpty)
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

    /// Each harness's names title its rows and match a search; a model it names by id keeps the id, and two of a section's
    /// models with one name are told apart by their ids.
    @Test func rowsShowTheNamesEachHarnessGivesItsModels() {
        var named = listing
        named.names = ["anthropic/claude-opus-5": "Claude Opus 5", "kestrel:openai-codex/gpt-6": "GPT-6",
                       "kestrel:openai-codex/gpt-6-mini": "GPT-6", "kestrel:anthropic/claude-opus-5": "Opus 5"]
        let picker = Picker(listing: named.forNewThreads)
        let pi = picker.sections(tab: .harness(.pi), current: nil)
        #expect(pi.first?.rows.map(\.title) == ["Claude Opus 5"])
        #expect(pi.first?.rows.first?.name == "Claude Opus 5")
        #expect(pi.last?.rows.map(\.title) == ["anthropic/claude-opus-5"], "OpenRouter names none, so its row keeps its id")
        let kestrel = picker.sections(tab: .harness(.kestrel), current: nil)
        #expect(kestrel.first?.rows.map(\.title) == ["openai-codex/gpt-6", "openai-codex/gpt-6-mini"])
        #expect(kestrel.first?.rows.allSatisfy { $0.name == nil } == true, "VoiceOver tells them apart too")
        #expect(kestrel.last?.rows.map(\.title) == ["Opus 5"])
        #expect(picker.rail(query: "opus 5").map(\.count) == [nil, 2, 1], "a search matches the name too")
        #expect(picker.rail(query: "claude-opus").map(\.count) == [nil, 2, 1], "and still the id")
    }

    /// A thread on Kestrel lists its own models as Kestrel knows them, with Kestrel's names.
    @Test func aHarnesssOwnListingKeepsItsNames() {
        var named = listing
        named.names = ["kestrel:openai-codex/gpt-6": "GPT-6", "anthropic/claude-opus-5": "Claude Opus 5"]
        #expect(named.models(of: .kestrel).names == ["openai-codex/gpt-6": "GPT-6"])
        #expect(named.models(of: .muse).names == nil)
    }

    @Test func recentCoversEveryHarnessNewestFirst() {
        let recent = ["kestrel:openai-codex/gpt-6", "gone/model", "anthropic/claude-opus-5"]
        let sections = picker.sections(tab: .recent, recent: recent, current: nil)
        #expect(sections.map(\.title) == ["Kestrel · OpenAI", "Pi · Anthropic"])
        #expect(sections.flatMap(\.rows).map(\.id) == ["kestrel:openai-codex/gpt-6", "anthropic/claude-opus-5"], "one no longer offered is left out")
    }

    @Test func recentDistinguishesProvidersThatShareADisplayName() {
        let ids = ["openai/gpt-6", "openai-codex/gpt-6"]
        let choices = Picker(entries: ids.map { .init(id: $0) })
        let recent = choices.sections(tab: .recent, recent: ids, current: nil)
        #expect(recent.flatMap(\.rows).map(\.title) == ids)
    }

    @Test func recentPreservesInterleavedSourcesAndTheExactHarness() {
        let claude = AgentEngine(rawValue: "claude")
        let ids = ["anthropic/opus", "claude:anthropic/opus", "anthropic/sonnet"]
        let choices = Picker(entries: ids.map { .init(id: $0) }, on: [.init(.pi), .init(claude)])
        let sections = choices.sections(tab: .recent, recent: ids + [ids[0]], current: ids[1])
        #expect(sections.flatMap(\.rows).map(\.id) == ids)
        #expect(sections.map(\.title) == ["Pi · Anthropic", "Claude Code · Anthropic", "Pi · Anthropic"])
        #expect(sections.flatMap(\.rows).filter(\.isCurrent).map(\.id) == [ids[1]])
        #expect(choices.openingTab(current: ids[1]) == .harness(claude))
        #expect(!picker.tabs.contains(.harness(claude)))
    }

    @Test func aHarnessOnWithNothingSignedInSaysSignIn() {
        let alone = Picker(listing: ModelListing(models: ["anthropic/claude-opus-5"], defaultModel: nil),
                           on: [.init(.pi), .init(id: .kestrel, name: "Kestrel")])
        #expect(alone.rail().map(\.signIn) == [false, false, true])
        #expect(alone.sections(tab: .harness(.kestrel), current: nil).isEmpty)
        #expect(Picker.emptyTitle("Kestrel") == "Nothing signed in for Kestrel")
        #expect(Picker.settingsTitle("Kestrel") == "Open Settings ▸ Kestrel")
    }

    @Test func enabledHarnessesSurviveAnEmptyCatalogAndDisabledPiStaysHidden() {
        var remote = ModelListing(models: ["acme/pi-only"], defaultModel: nil, newThreadModels: [], enabledHarnesses: ["kestrel"])
        for listing in [remote.forNewThreads, remote.everyHarness] {
            let picker = Picker(listing: listing)
            #expect(picker.tabs == [.recent, .harness(.kestrel)])
            #expect(picker.rail().last?.signIn == true)
            #expect(picker.openingTab(current: "acme/pi-only") == .harness(.kestrel))
            #expect(picker.models.isEmpty)
        }
        remote.enabledHarnesses = []
        #expect(Picker(listing: remote.everyHarness).openingTab(current: nil) == .recent)
    }

    /// A thread switches harness with its model: its picker offers every harness that is on, as New thread's does.
    @Test func anExistingThreadOffersEveryHarness() {
        let picker = Picker(listing: listing.everyHarness)
        #expect(picker.rail(query: "opus").map(\.count) == [nil, 2, 1])
        #expect(picker.sections(tab: .harness(.pi), query: "opus", current: nil).map(\.title)
                == ["Pi · Anthropic", "Pi · OpenRouter", "Kestrel · Anthropic"])
        #expect(picker.sections(tab: .recent, recent: ["kestrel:openai-codex/gpt-6", "anthropic/claude-opus-5"], current: nil)
            .map(\.title) == ["Kestrel · OpenAI", "Pi · Anthropic"], "Recent covers every harness")
        #expect(picker.openingTab(current: "kestrel:openai-codex/gpt-6") == .harness(.kestrel))
        #expect(picker.tabs == [.recent, .harness(.pi), .harness(.kestrel)])
    }

    /// A pick on the thread's own harness changes its model as that harness names it; one on another harness names the harness,
    /// pi included, so the host switches the thread to it.
    @Test func aPickOnAnotherHarnessNamesThatHarness() {
        #expect(Picker.threadModelChange(for: "anthropic/claude-opus-5", on: .pi) == "anthropic/claude-opus-5")
        #expect(Picker.threadModelChange(for: "kestrel:openai/gpt-6.1", on: .pi) == "kestrel:openai/gpt-6.1")
        #expect(Picker.threadModelChange(for: "kestrel:openai/gpt-6.1", on: .kestrel) == "openai/gpt-6.1")
        #expect(Picker.threadModelChange(for: "anthropic/claude-opus-5", on: .kestrel) == "pi:anthropic/claude-opus-5")
        #expect(AgentEngine.parse("pi:anthropic/claude-opus-5") == (.pi, "anthropic/claude-opus-5"))
    }

    @Test func aThreadOnAnotherHarnessSwitchesAmongItsOwnModelsAsItKnowsThem() {
        let own = listing.models(of: .kestrel)
        #expect(own.models == ["openai-codex/gpt-6", "openai-codex/gpt-6-mini", "anthropic/claude-opus-5"])
        #expect(own.contexts?["openai-codex/gpt-6"] == "400K")
        #expect(own.offeredServiceTiers("openai-codex/gpt-6") == [.standard, .fast])
        #expect(listing.models(of: .pi) == listing)
        #expect(listing.everyHarness.models.count == 5)
    }

    @Test func antigravityGroupsClaudeAndOpenAIModelsUnderTheirOwnProviders() {
        let picker = Picker(entries: [
            .init(id: "antigravity:google/gemini-3-pro", name: "Gemini 3 Pro"),
            .init(id: "antigravity:google/claude-sonnet-4-6", name: "Claude Sonnet 4.6"),
            .init(id: "antigravity:google/gpt-oss-120b", name: "GPT OSS 120B"),
        ], on: [.init(.antigravity)])
        let sections = picker.sections(tab: .harness(.antigravity), current: nil)
        #expect(sections.map(\.title) == ["Google", "Anthropic", "OpenAI"])
        #expect(sections[0].rows.map(\.id) == ["antigravity:google/gemini-3-pro"])
        #expect(sections[1].rows.map(\.id) == ["antigravity:google/claude-sonnet-4-6"])
        #expect(sections[2].rows.map(\.id) == ["antigravity:google/gpt-oss-120b"])
    }
}
