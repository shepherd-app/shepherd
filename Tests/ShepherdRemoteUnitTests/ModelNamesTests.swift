import Foundation
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdRemote
import Testing

/// A surface that holds only a model's id (a saved default, a run, a search preview) names it from the listings read.
@Suite("Model names")
struct ModelNamesTests {
    private let listing = ModelListing(
        models: ["anthropic/claude-opus-5"], defaultModel: nil,
        newThreadModels: ["anthropic/claude-opus-5", "kestrel:anthropic/claude-opus-5", "kestrel:openai/gpt-6"],
        names: ["anthropic/claude-opus-5": "Claude Opus 5", "kestrel:anthropic/claude-opus-5": "Opus 5",
                "kestrel:openai/gpt-6": "GPT-6"])

    @Test func anIDIsNamedAsListedOrWithoutItsHarness() {
        let names = ModelNameLookup([listing])
        #expect(names.name(of: "anthropic/claude-opus-5") == "Claude Opus 5")
        #expect(names.name(of: "pi:anthropic/claude-opus-5") == "Claude Opus 5")
        #expect(names.name(of: "kestrel:anthropic/claude-opus-5") == "Opus 5")
        // A Kestrel thread's own model is saved without its harness.
        #expect(names.name(of: "openai/gpt-6") == "GPT-6")
        #expect(names.name(of: "openai/gpt-6-mini") == nil)
        #expect(names.title("openai/gpt-6-mini") == "gpt-6-mini", "a model no listing named keeps its id")
        #expect(ModelNameLookup.none.name(of: "anthropic/claude-opus-5") == nil)
    }

    @Test @MainActor func learningTheSameNamesAgainChangesNothing() {
        let names = ModelNames()
        names.learn(listing)
        let first = names.lookup
        names.learn(listing)
        names.learn(ModelListing(models: ["x/y"], defaultModel: nil))
        #expect(names.lookup == first)
        #expect(names.title("anthropic/claude-opus-5") == "Claude Opus 5")
    }

    @Test func onlyNamesThatSayMoreThanTheIDAreKept() {
        let kept = ModelListing.names([("anthropic/claude-opus-5", "Claude Opus 5"), ("local/qwen", "qwen"),
                                       ("local/plain", "local/plain"), ("local/blank", "  "), ("local/none", nil)])
        #expect(kept == ["anthropic/claude-opus-5": "Claude Opus 5"])
        #expect(ModelListing.names([("local/qwen", "qwen")]) == nil)
    }

    @Test func chipsShowTheNameElseTheirIDForm() {
        #expect(NativeModelChoices.title("anthropic/claude-opus-4-5-20251101", name: nil) == "claude-opus-4-5-20251101")
        #expect(NativeModelChoices.chipTitle("anthropic/claude-opus-4-5-20251101", name: nil) == "Opus 4.5-20251101")
        #expect(NativeModelChoices.chipTitle("kestrel:anthropic/claude-opus-4-5-20251101", name: "Claude Opus 4.5") == "Opus 4.5")
    }

    @Test func runsAndLoopStepsNameTheirModels() {
        let names = ModelNameLookup([listing])
        #expect(nativeModelTag("anthropic/claude-opus-5", names: names) == "Claude Opus 5")
        #expect(nativeModelTag("fixture/fable-5-1", names: names) == "fable-5-1")
        let step = LoopStepModel(model: "anthropic/claude-opus-5", thinking: .high)
        #expect(LoopSpecForm.modelWords(step, names: names) == "Claude Opus 5 · high")
    }
}
