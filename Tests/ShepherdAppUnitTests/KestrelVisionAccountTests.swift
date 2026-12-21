import Testing
@testable import ShepherdApp

struct KestrelVisionAccountTests {
    @MainActor @Test func failedSubscriptionReadIsNotAConfirmedSignOut() async throws {
        let account = InMemorySecretStore()
        let login = KestrelAccountStore.Login(id: "openai", name: "OpenAI", status: {
            guard let email = account.value(for: "email") else { throw CancellationError() }
            return email
        }, start: { _, _ in }, logout: {})
        let store = KestrelAccountStore(secrets: InMemorySecretStore(), logins: [login], environment: [:]) { _, _ in }
        let first = await store.inventory().first
        #expect(first?.detail == "Account unavailable")
        #expect(first?.problem == "Couldn’t read this account.")
        try account.set("alex@example.com", for: "email")
        let recovered = await store.inventory().first
        #expect(recovered?.isSignedIn == true)
        #expect(recovered?.problem == nil)
    }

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
