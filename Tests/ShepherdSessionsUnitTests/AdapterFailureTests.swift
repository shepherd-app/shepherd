import Foundation
import Testing
@testable import ShepherdSessions

/// The app prints an adapter's `errorDescription` as it goes, and the thread's banner shows that line.
@Suite("Adapter failures")
struct AdapterFailureTests {
    @Test(arguments: [MuseFailure("The program disconnected.") as Error, CodexFailure("The program disconnected."),
                      AntigravityFailure("The program disconnected.")])
    func saysItsOwnSentence(error: Error) {
        #expect((error as? LocalizedError)?.errorDescription == "The program disconnected.")
    }
}
