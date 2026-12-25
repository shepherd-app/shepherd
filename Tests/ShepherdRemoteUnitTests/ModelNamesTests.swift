import Foundation
import ShepherdCore
@testable import ShepherdProtocol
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

    @Test func aHarnessesOwnNameWinsAndAnIDRepeatedAsANameIsSpelledOut() {
        let names = ModelListing.names([("openai/gpt-6", "GPT-6"), ("meta/muse-image-2.0", "Muse Image 2"),
                                        ("meta/muse-wonder-full-1.0", "muse-wonder-full-1.0"), ("local/plain", "local/plain"),
                                        ("local/blank", "  "), ("local/none", nil), ("local/model.gguf", "model.gguf")])
        #expect(names == ["openai/gpt-6": "GPT-6", "meta/muse-image-2.0": "Muse Image 2",
                          "meta/muse-wonder-full-1.0": "Muse Wonder Full 1.0", "local/plain": "Plain",
                          "local/blank": "Blank", "local/none": "None"])
        #expect(ModelListing.names([("local/model.gguf", nil)]) == nil)
    }

    @Test(arguments: [
        ("meta/muse-ember-1.1", "Muse Ember 1.1"), ("openai/gpt-6-mini", "GPT 6 Mini"), ("zai/glm-4.6", "GLM 4.6"),
        ("anthropic/claude-opus-4-5-20251101", "Claude Opus 4.5 20251101"), ("anthropic/claude-3-5-sonnet", "Claude 3.5 Sonnet"),
        ("openai/gpt-4o-2024-08-06", "GPT 4o 2024-08-06"), ("ollama/qwen2.5-coder:7b", "Qwen2.5 Coder 7b"),
        ("router/maker/some_model-v2", "Some Model V2"), ("local/Qwen3-Coder-30B", "Qwen3 Coder 30B"),
        ("bedrock/us.maker.some-model", nil), ("local/model.gguf", nil), ("anthropic/opus[1m]", nil), ("", nil)
    ] as [(String, String?)])
    func anIDIsSpelledByItsShape(id: String, name: String?) {
        #expect(ModelListing.readableName(id) == name)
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
