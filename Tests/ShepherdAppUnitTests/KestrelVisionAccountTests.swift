import Testing
@testable import ShepherdApp

struct KestrelVisionAccountTests {
    @Test func onlyTheSelectedKestrelReaderGetsItsOwnAccount() {
        let store = InMemorySecretStore(["deepseek": "fixture-primary", "openai-api": "fixture-reader", "kimi": "unused"])
        let args = ["--provider", "deepseek", "--model", "blind"]
        let primary = ["deepseek": "fixture-primary"]
        for selection in ["", "pi:openai/reader", "kestrel:openai-codex/reader"] {
            #expect(KestrelAccountStore.engineKeys(arguments: args, store: store, visionModel: selection) == primary)
        }
        #expect(KestrelAccountStore.engineKeys(arguments: args, store: store, visionModel: "kestrel:openai/reader")
                == ["deepseek": "fixture-primary", "openai-api": "fixture-reader"])
        #expect(KestrelAccountStore.engineKeys(arguments: args + ["--base-url", "https://example.org"], store: store,
                                                visionModel: "kestrel:openai/reader").isEmpty)
    }
}
