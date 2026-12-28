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

    private func starting(_ listing: ModelListing?, host: UUID?, saved: String?, space: String? = nil, unread: Bool = false,
                          _ defaults: UserDefaults) -> NewThreadReadiness.Choice {
        LastNewThreadModel.starting(spaceModel: space, hostModel: saved, listing: listing, host: host, spaceModelUnread: unread, defaults: defaults)
    }

    @Test func newThreadOpensOnTheLastModelUsedOnlyWhereAnotherHarnessIsOffered() throws {
        let defaults = try #require(UserDefaults(suiteName: "harness-model-tests-\(UUID().uuidString)"))
        let host = UUID(), saved = "anthropic/claude-opus"
        let plain = ModelListing(models: ["anthropic/claude-opus", "openai/gpt-6"], defaultModel: "anthropic/claude-opus")
        LastNewThreadModel.record("openai/gpt-6", host: host, defaults: defaults)
        #expect(starting(plain, host: host, saved: saved, defaults) == .init(model: saved, picked: false),
                "a host with pi alone opens on its default, as ever")
        #expect(starting(both, host: host, saved: saved, defaults) == .init(model: saved, picked: false), "the last one used is no longer offered")
        LastNewThreadModel.record("kestrel:anthropic/claude-opus", host: host, defaults: defaults)
        #expect(starting(both, host: host, saved: saved, defaults) == .init(model: "kestrel:anthropic/claude-opus", picked: true))
        #expect(starting(both, host: UUID(), saved: saved, defaults).model == saved, "each host keeps its own")
        LastNewThreadModel.record("", host: host, defaults: defaults)
        #expect(starting(both, host: host, saved: nil, defaults).model == "kestrel:anthropic/claude-opus", "no model is no pick")
    }

    /// Nothing chosen is nothing chosen, whatever a harness lists first or its own default is; and a choice that is gone stays.
    @Test func nothingIsPickedInAChoicesPlace() throws {
        let defaults = try #require(UserDefaults(suiteName: "harness-model-tests-\(UUID().uuidString)"))
        let host = UUID()
        #expect(starting(both, host: host, saved: nil, defaults).model.isEmpty)
        let alone = ModelListing(models: ["anthropic/claude-opus"], defaultModel: "anthropic/claude-opus", newThreadModels: ["kestrel:openai-codex/gpt-6"])
        #expect(starting(alone, host: host, saved: "anthropic/claude-opus", defaults).model == "anthropic/claude-opus")
        #expect(starting(alone, host: host, saved: "anthropic/claude-opus", space: "acme/gone", defaults).model == "acme/gone")
        LastNewThreadModel.record("muse:meta/spark", host: host, defaults: defaults)
        #expect(starting(alone, host: host, saved: nil, defaults) == .init(model: "muse:meta/spark", picked: true))
    }

    @Test func antigravityIsTheDefaultOnlyWhereItIsTheOneHarnessOn() {
        let gemini = "antigravity:google/gemini-pro", kestrel = "kestrel:openai-codex/gpt-6"
        // pi is off, so its default is offered nowhere.
        func opening(_ models: [String], on: [String]) -> String? {
            let listing = ModelListing(models: ["anthropic/claude-opus"], defaultModel: "anthropic/claude-opus", newThreadModels: models,
                                       enabledHarnesses: on)
            #expect(listing.forNewThreads.forNewThreads == listing.forNewThreads)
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
            LastNewThreadModel.starting(spaceModel: spaceModel, hostModel: "anthropic/claude-opus", listing: listing, host: host, defaults: defaults).model
        }
        let offered = both.forNewThreads
        #expect(starting("openai/gpt-6", nil) == "openai/gpt-6", "before the catalog answers")
        let space = try #require(offered.models.last)
        #expect(starting(space, offered) == space)
        #expect(starting("acme/gone", offered) == "acme/gone", "a model the host no longer offers stays, for the form to say so")
        #expect(starting(nil, offered) == "kestrel:anthropic/claude-opus")
        #expect(starting(nil, nil) == "anthropic/claude-opus")
        #expect(LastNewThreadModel.starting(spaceModel: nil, hostModel: "anthropic/claude-opus", listing: offered, host: host,
                                            spaceModelUnread: true, defaults: defaults).model.isEmpty, "an unread Startup model is the host's to apply")
    }
}
