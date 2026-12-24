import Foundation
import Testing
@testable import ShepherdSessions

/// A conversation's id comes from a saved state or a client, and names files under a harness's home.
@Suite("Session ids in paths")
struct SessionIDPathTests {
    /// The home sits a folder down the temporary one, so what a bad id reaches is still the test's own.
    @Test func removingLaunchFilesLeavesAFileOutsideThePromptsFolder() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let home = dir.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent("prompts"), withIntermediateDirectories: true)
        let decoy = home.appendingPathComponent("decoy.md")
        try Data("keep".utf8).write(to: decoy)

        KestrelSessionFile.removeLaunchFiles(sessionID: "../decoy", home: home)

        #expect(FileManager.default.fileExists(atPath: decoy.path))
    }

    @Test func aSeedIsNotWrittenOutsideItsFolder() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let seeds = dir.appendingPathComponent("seeds", isDirectory: true)

        #expect(throws: (any Error).self) { _ = try HarnessHistory.writeSeed(Data("{}".utf8), directory: seeds, sessionID: "../decoy") }

        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("decoy.json").path))
    }
}
