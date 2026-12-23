import Foundation
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdRemote
import Testing

@Suite("Models of more than one harness")
struct HarnessModelTests {
    private let both = ModelListing(models: ["anthropic/claude-opus"], defaultModel: "anthropic/claude-opus",
                                    newThreadModels: ["anthropic/claude-opus", "kestrel:anthropic/claude-opus", "kestrel:openai-codex/gpt-6"])

    @Test func aSectionNamesItsHarnessOnlyWhereTheHostOffersMoreThanPis() {
        #expect(NativeModelChoices.sectionTitle("anthropic", mixed: false) == "Anthropic")
        #expect(NativeModelChoices.sectionTitle("anthropic", mixed: true) == "Pi · Anthropic")
        #expect(NativeModelChoices.sectionTitle("kestrel:openai-codex", mixed: true) == "Kestrel · OpenAI")
        #expect(NativeModelChoices.sectionTitle("kestrel:anthropic", mixed: false) == "Kestrel · Anthropic", "another harness's is always named")
        #expect(!NativeModelChoices.mixesHarnesses(both.models) && NativeModelChoices.mixesHarnesses(both.forNewThreads.models))
        let sections = NativeModelChoices.sections(both.forNewThreads.models, current: nil)
        #expect(sections.map(\.title) == ["anthropic", "kestrel:anthropic", "kestrel:openai-codex"], "the same provider under two harnesses is two sections")
    }

    @Test func newThreadOpensOnTheLastModelUsedOnlyWhereAnotherHarnessIsOffered() throws {
        let defaults = try #require(UserDefaults(suiteName: "harness-model-tests-\(UUID().uuidString)"))
        let host = UUID()
        let plain = ModelListing(models: ["anthropic/claude-opus", "openai/gpt-6"], defaultModel: "anthropic/claude-opus")
        LastNewThreadModel.record("openai/gpt-6", host: host, defaults: defaults)
        #expect(LastNewThreadModel.opening(plain, host: host, current: "anthropic/claude-opus", defaults: defaults) == nil,
                "a host with pi alone opens on its default, as ever")

        #expect(LastNewThreadModel.opening(both, host: host, current: "anthropic/claude-opus", defaults: defaults) == nil,
                "the last one used is no longer offered")
        LastNewThreadModel.record("kestrel:anthropic/claude-opus", host: host, defaults: defaults)
        #expect(LastNewThreadModel.opening(both, host: host, current: "anthropic/claude-opus", defaults: defaults) == "kestrel:anthropic/claude-opus")
        #expect(LastNewThreadModel.opening(both, host: UUID(), current: "anthropic/claude-opus", defaults: defaults) == nil, "each host keeps its own")
        LastNewThreadModel.record("", host: host, defaults: defaults)
        #expect(LastNewThreadModel.opening(both, host: host, current: "", defaults: defaults) == "kestrel:anthropic/claude-opus", "no model is no pick")

        // pi off: its default is not offered, so the page opens on the first model that is.
        let alone = ModelListing(models: ["anthropic/claude-opus"], defaultModel: "anthropic/claude-opus", newThreadModels: ["kestrel:openai-codex/gpt-6"])
        #expect(LastNewThreadModel.opening(alone, host: nil, current: "anthropic/claude-opus", defaults: defaults) == "kestrel:openai-codex/gpt-6")
    }

    @Test func antigravityIsTheDefaultOnlyWhereItIsTheOneHarnessOn() throws {
        let defaults = try #require(UserDefaults(suiteName: "harness-model-tests-\(UUID().uuidString)"))
        let gemini = "antigravity:google/gemini-pro", kestrel = "kestrel:openai-codex/gpt-6"
        // pi is off, so its default is offered nowhere.
        func opening(_ models: [String], on: [String]) -> String? {
            let listing = ModelListing(models: ["anthropic/claude-opus"], defaultModel: "anthropic/claude-opus", newThreadModels: models,
                                       enabledHarnesses: on)
            #expect(listing.forNewThreads.forNewThreads == listing.forNewThreads)
            #expect(LastNewThreadModel.opening(listing, host: nil, current: "anthropic/claude-opus", defaults: defaults) == listing.forNewThreads.defaultModel)
            return listing.forNewThreads.defaultModel
        }
        #expect(opening([gemini], on: ["antigravity"]) == gemini)
        #expect(opening([gemini, kestrel], on: ["antigravity", "kestrel"]) == kestrel, "whatever the order")
        #expect(opening([gemini], on: ["kestrel", "antigravity"]) == nil, "Kestrel is signed out: the person chooses")
        #expect(AgentEngine.byDefault([AgentEngine.pi, .antigravity, .kestrel, .muse], engine: { $0 }) == [.pi, .kestrel, .muse, .antigravity])
    }

    @Test func aSpacesStartupModelComesBeforeTheHostsDefaultAndTheLastUsed() throws {
        let defaults = try #require(UserDefaults(suiteName: "harness-model-tests-\(UUID().uuidString)"))
        let host = UUID()
        LastNewThreadModel.record("kestrel:anthropic/claude-opus", host: host, defaults: defaults)
        func starting(_ spaceModel: String?, _ listing: ModelListing?) -> String {
            LastNewThreadModel.starting(spaceModel: spaceModel, hostModel: "anthropic/claude-opus", listing: listing, host: host, defaults: defaults)
        }
        let offered = both.forNewThreads
        #expect(starting("openai/gpt-6", nil) == "openai/gpt-6", "before the catalog answers")
        let space = try #require(offered.models.last)
        #expect(starting(space, offered) == space)
        #expect(starting("acme/gone", offered) == "kestrel:anthropic/claude-opus", "a model the host no longer offers is passed over")
        #expect(starting(nil, offered) == "kestrel:anthropic/claude-opus")
        #expect(starting(nil, nil) == "anthropic/claude-opus")
        #expect(LastNewThreadModel.starting(spaceModel: nil, hostModel: "anthropic/claude-opus", listing: offered, host: host,
                                            spaceModelUnread: true, defaults: defaults) == "", "an unread Startup model is the host's to apply")
    }
}
