import Foundation
import Testing
@testable import ShepherdSessions

/// A failed git command's stderr as the record keeps it: progress redraws gone, the failure's own
/// lines kept, the tail within the record's byte limit.
@Suite("Git failure text")
struct GitOutputTextTests {
    @Test func tenKilobytesOfProgressDoesNotBuryTheFatalLine() {
        var text = ""
        for percent in stride(from: 0, through: 100, by: 1) {
            text += "Updating files:  \(percent)% (\(percent * 40)/4000)\r"
            text += String(repeating: "remote: Counting objects:  50% (5000/10000)\n", count: 2)
        }
        #expect(text.utf8.count > 10_000)
        text += "fatal: No space left on device\n"

        let failure = GitOutputText.failure(text)
        #expect(failure == "fatal: No space left on device")
        #expect(failure.utf8.count <= 4096)
    }

    @Test func theRealErrorLinesSurviveInOrder() {
        let text = """
        Updating files:  99% (99/100)\rerror: unable to index file a.txt
        fatal: failed to write file a.txt: No space left on device
        hint: see 'git help' for details
        """
        #expect(GitOutputText.failure(text) == """
        error: unable to index file a.txt
        fatal: failed to write file a.txt: No space left on device
        hint: see 'git help' for details
        """)
    }

    @Test func aFailureAfterTheFatalLineIsKeptBeforeIt() {
        // `git worktree add` on a full disk: an `error:` line, then the fatal one it died with.
        let text = "error: unable to create file .git/index.lock\nfatal: Could not write new index file.\n"
        #expect(GitOutputText.failure(text) == "error: unable to create file .git/index.lock\nfatal: Could not write new index file.")
    }

    @Test func theTailSurvivesTheByteLimitWholeLines() {
        let lines = (0..<300).map { "error: file \($0) could not be written to the device" }
        let failure = GitOutputText.failure(lines.joined(separator: "\n") + "\nfatal: No space left on device\n")
        #expect(failure.utf8.count <= 4096)
        #expect(failure.hasPrefix("…\n"))
        #expect(failure.hasSuffix("fatal: No space left on device"))
        #expect(!failure.contains("error: file 0 "))
    }

    @Test func progressOnlyAndEmptyAreEmpty() {
        #expect(GitOutputText.failure("") == "")
        #expect(GitOutputText.failure("Updating files: 100% (1/1)\r\nCloning into bare repository 'x'...\n") == "")
        #expect(GitOutputText.failure("Receiving objects: 100% (8/8), done.\nTotal 8 (delta 0), reused 0 (delta 0)\n") == "")
    }
}
