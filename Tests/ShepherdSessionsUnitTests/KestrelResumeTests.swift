import Foundation
import Testing
@testable import ShepherdSessions

/// What a moved Kestrel thread's installed conversation must prove before it starts (`KestrelResume.capture`), on
/// scratch files: whole files with a committed record each prove it, missing files mean nothing to resume, and
/// replaced, truncated, or partial files refuse instead of starting on a stranger's history.
@Suite("A moved Kestrel conversation's proof")
struct KestrelResumeTests {
    private static let sessionID = "moved-kestrel-session"
    private static let session = "kestrel-session-v1\ncommitted-record\n"
    private static let transcript = #"{"role":"user","content":[{"type":"text","text":"hi"}]}"# + "\n"
    private static let note = #"{"role":"custom","content":[{"type":"text","text":"Moved to Mac mini"}],"timestamp":1}"# + "\n"

    @Test func unsafeStaleTranscriptRefusesBeforeRemovingTheSession() throws {
        let (home, cwd, remove) = try layout()
        defer { remove() }
        let session = try plant(session: Self.session, transcript: nil, home: home, cwd: cwd)
        let transcript = KestrelSessionFile.transcript(beside: session)
        try FileManager.default.createDirectory(at: transcript, withIntermediateDirectories: false)
        let unrelated = transcript.appendingPathComponent("keep")
        try Data([7]).write(to: unrelated)
        #expect(throws: KestrelSessionFile.Failure.self) {
            try KestrelSessionFile.clearMoveFiles(sessionID: Self.sessionID, cwd: cwd.path, home: home)
        }
        #expect(try Data(contentsOf: session) == Data(Self.session.utf8))
        #expect(try Data(contentsOf: unrelated) == Data([7]))
    }

    private func layout() throws -> (home: URL, cwd: URL, remove: () -> Void) {
        let dir = try makeTempDirectory()
        let home = dir.appendingPathComponent("kestrel", isDirectory: true)
        let cwd = dir.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        return (home, cwd, { try? FileManager.default.removeItem(at: dir) })
    }

    private func plant(session: String?, transcript: String?, home: URL, cwd: URL) throws -> URL {
        let file = KestrelSessionFile.sessionURL(sessionID: Self.sessionID, cwd: cwd.path, home: home)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let session { try Data(session.utf8).write(to: file) }
        if let transcript { try Data(transcript.utf8).write(to: KestrelSessionFile.transcript(beside: file)) }
        return file
    }

    private func capture(home: URL, cwd: URL) throws -> KestrelResume? {
        try KestrelResume.capture(session: Self.sessionID, cwd: cwd.path, home: home)
    }

    /// No installed files: a thread that never ran starts fresh, without proof.
    @Test func missingFilesMeanNothingToResume() throws {
        let (home, cwd, remove) = try layout()
        defer { remove() }
        #expect(try capture(home: home, cwd: cwd) == nil)
    }

    /// Whole files with a committed record each: the conversation is proved, current, and where it was planted.
    @Test func wholeFilesProveTheConversation() throws {
        let (home, cwd, remove) = try layout()
        defer { remove() }
        let file = try plant(session: Self.session, transcript: Self.transcript, home: home, cwd: cwd)
        let proof = try #require(try capture(home: home, cwd: cwd))
        #expect(proof.file == file)
        #expect(proof.current)
    }

    /// The session replaced by bytes with no record: refused, not resumed.
    @Test func replacedSessionRefuses() throws {
        let (home, cwd, remove) = try layout()
        defer { remove() }
        _ = try plant(session: "not a session at all", transcript: Self.transcript, home: home, cwd: cwd)
        #expect(throws: AgentStartFailure.self) { try self.capture(home: home, cwd: cwd) }
    }

    /// The transcript truncated to nothing: refused, not resumed.
    @Test func truncatedTranscriptRefuses() throws {
        let (home, cwd, remove) = try layout()
        defer { remove() }
        _ = try plant(session: Self.session, transcript: "", home: home, cwd: cwd)
        #expect(throws: AgentStartFailure.self) { try self.capture(home: home, cwd: cwd) }
    }

    /// Only one side of the pair: a partial copy refuses instead of falling through to a same-id seed.
    @Test(arguments: [true, false])
    func partialCopyRefuses(sessionOnly: Bool) throws {
        let (home, cwd, remove) = try layout()
        defer { remove() }
        _ = try plant(session: sessionOnly ? Self.session : nil, transcript: sessionOnly ? nil : Self.transcript,
                      home: home, cwd: cwd)
        #expect(throws: AgentStartFailure.self) { try self.capture(home: home, cwd: cwd) }
    }

    /// A transcript holding only the install's move note still proves: the note is a readable message, and the stamps
    /// still bind the pair against later change.
    @Test func noteOnlyTranscriptStillProves() throws {
        let (home, cwd, remove) = try layout()
        defer { remove() }
        _ = try plant(session: Self.session, transcript: Self.note, home: home, cwd: cwd)
        let proof = try #require(try capture(home: home, cwd: cwd))
        #expect(proof.current)
    }
}
