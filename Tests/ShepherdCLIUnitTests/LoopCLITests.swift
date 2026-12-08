import Testing
@testable import shepherd_cli

/// `shepherd-cli loop …` hands its words over to the app's own executable (`Shepherd --loop …`, `LoopCommand`).
@Suite("shepherd-cli loop")
struct LoopCLITests {
    @Test func itsWordsGoToTheAppAfterTheLoopArgument() {
        #expect(LoopCLI.appArguments(["context", "Checkout latency", "--json"]) == ["--loop", "context", "Checkout latency", "--json"])
        #expect(LoopCLI.appArguments(["signal", "Security", "-"]) == ["--loop", "signal", "Security", "-"])
    }
}
