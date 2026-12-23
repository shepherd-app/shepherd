import ShepherdProtocol
import ShepherdRemote
import Testing

@Suite("Codex account words and addresses")
struct CodexAccountTextTests {
    @Test(arguments: ["https://auth.openai.com/codex/device", "https://chatgpt.com/auth", "https://openai.com/device"])
    func opensOpenAIsOwnPages(address: String) {
        #expect(CodexAccount.verificationURL(address) != nil)
    }

    @Test(arguments: ["http://auth.openai.com", "https://auth.openai.com.evil.invalid", "https://notopenai.com",
                      "https://x@openai.com", "https://openai.com:8443", "file:///etc/hosts"])
    func refusesOtherAddresses(address: String) {
        #expect(CodexAccount.verificationURL(address) == nil)
    }

    /// Shepherd's own hooks reader still reads that folder, so the page can't say it is never used.
    @Test func theHomeNoteNamesTheHooksItStillReads() {
        #expect(CodexAccount.home.contains("Threads don't use the sign-in, settings or history in ~/.codex, except its hooks"))
        #expect(CodexAccount.home.contains("Settings ▸ Hooks"))
    }

    @Test func oneLoginSaysWhatItReplaces() {
        let chatgpt = HostProviderStatus(id: "openai", name: "ChatGPT", badge: "Subscription", auth: .notSignedIn)
        var key = HostProviderStatus(id: "openai-api", name: "OpenAI", badge: "API key", auth: .apiKey)
        #expect(CodexAccount.replaces(chatgpt, among: [chatgpt, key]) == "This replaces your API key.")
        #expect(CodexAccount.replaces(key, among: [chatgpt, key]) == nil)
        key.auth = .notSignedIn
        #expect(CodexAccount.replaces(chatgpt, among: [chatgpt, key]) == nil)
    }

    @Test(arguments: [
        ("Not installed", "Install Codex on Studio in Shepherd Settings before signing in."),
        ("0.140.0, needs 0.154.0", "Codex 0.140.0 is too old. Update it to 0.154.0 or later."),
    ])
    func saysWhyAHostsCodexCannotRun(note: String, message: String) {
        #expect(CodexAccount.unavailable(note: note, host: "Studio") == message)
    }
}
