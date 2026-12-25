// What the composer says while a harness switch waits for the turn to end, on every client.

/// "Moves to Codex when this turn ends" while a pick waits for the run to end (`NativeThreadSnapshot.movesTo`); nil with
/// no such wait, and once the turn is over.
public func nativeHeldSwitchNote(movesTo: String?, running: Bool) -> String? {
    guard running, let movesTo, !movesTo.isEmpty else { return nil }
    return "Moves to \(movesTo) when this turn ends"
}
