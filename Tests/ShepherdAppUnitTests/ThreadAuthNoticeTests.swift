import Foundation
import Testing
@testable import ShepherdApp

/// What the end of a thread says while it waits for your pi, and when it isn't signed in
/// (AgentNotSignedIn, PiAuthStates).
@Suite("Thread sign-in notices")
struct ThreadAuthNoticeTests {
    @Test(arguments: [("anthropic", "Anthropic"), ("kimi-coding", "Kimi")])
    func theCardSaysWhyInTheProvidersName(provider: String, name: String) {
        let notSignedIn = ThreadAuthNotice.reason(provider: provider, skipped: false)
        let skipped = ThreadAuthNotice.reason(provider: provider, skipped: true)
        #expect(notSignedIn.contains(name) && skipped.contains(name), "the reason names the provider by its display name, not its id")
        #expect(notSignedIn != skipped, "a skipped sign-in says so, which a plain missing one does not")
        #expect(notSignedIn.contains("message is kept"), "the person is told the message is safe")
    }

    /// L2: a model pi has no provider for is no sign-in's fault; the card says so and offers another model.
    @Test func aProviderPiDoesNotKnowIsNotASignInProblem() {
        #expect(!ThreadAuthNotice.known("cpa") && ThreadAuthNotice.known("anthropic") && ThreadAuthNotice.known("openai-codex"))
        #expect(ThreadAuthNotice.reason(provider: "cpa", skipped: false).hasPrefix("Shepherd’s pi has no provider named cpa;"))
    }


}
