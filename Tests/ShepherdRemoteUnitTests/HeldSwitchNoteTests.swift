import Testing
@testable import ShepherdRemote

struct HeldSwitchNoteTests {
    @Test func aHeldSwitchIsSaidOnlyWhileTheTurnRuns() {
        #expect(nativeHeldSwitchNote(movesTo: "Claude Code", running: true) == "Moves to Claude Code when this turn ends")
        #expect(nativeHeldSwitchNote(movesTo: "Claude Code", running: false) == nil)
        #expect(nativeHeldSwitchNote(movesTo: nil, running: true) == nil)
        #expect(nativeHeldSwitchNote(movesTo: "", running: true) == nil)
    }
}
