import Foundation
@testable import ShepherdSessions
import ShepherdTestSupport
import Testing

@Suite(.integrationTimeLimit)
struct SubagentForkTests {
    private let scratch = ScratchDirectories()

    /// A Kestrel helper's published file is its transcript, which has no pi header: Kestrel copies the session beside it.
    @Test func aKestrelHelperForksThroughKestrelsOwnCopy() throws {
        let root = try scratch.make("subagent-fork")
        // Stands in for `--copy-session <file> --to <dir> --id <id> --cwd <cwd>`.
        let script = root.appendingPathComponent("kestrel.sh")
        try Data(#"mkdir -p "$4" && cp "$2" "$4/$6.harness-session""#.utf8).write(to: script)
        let kestrel = KestrelEngine(command: ["/bin/sh", script.path], home: root.appendingPathComponent("home"))
        try Data("session".utf8).write(to: root.appendingPathComponent("session.harness-session"))
        let transcript = root.appendingPathComponent("session.harness-transcript")
        try Data(#"{"role":"user","content":"task"}"#.utf8).write(to: transcript)

        let id = try SubagentFork.session(model: "kestrel:fixture/model", file: transcript.path, cwd: root.path,
                                          sessionsRoot: root, kestrel: kestrel)
        #expect(FileManager.default.contents(atPath: kestrel.sessionFile(sessionID: id, cwd: root.path).path) == Data("session".utf8))
    }

    @Test func aMuseHelperIsRefused() throws {
        let root = try scratch.make("subagent-fork")
        #expect(!SubagentFork.supports("muse:fixture/model"))
        let failure = #expect(throws: PiSessionFile.ForkFailure.self) {
            _ = try SubagentFork.session(model: "muse:fixture/model", file: root.appendingPathComponent("none").path,
                                         cwd: root.path, sessionsRoot: root, kestrel: KestrelEngine(command: [], home: root))
        }
        #expect(failure?.message == SubagentFork.refusal)
        #expect(!SubagentFork.supports("antigravity:google/fixture-model"))
    }
}
