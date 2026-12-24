import Foundation
import ShepherdCore

/// What an adapter harness (Muse Code, Codex) keeps of a thread beside its engine's own session: a portable transcript at
/// `<home>/sessions/<id>.harness-transcript`, and the instructions the thread starts with.
enum AdapterSession {
    static func transcript(sessionID: String, home: URL) -> URL? {
        guard MuseHarness.validID(sessionID) else { return nil }
        let file = home.appendingPathComponent("sessions/\(sessionID).harness-transcript")
        return FileManager.default.fileExists(atPath: file.path) ? file : nil
    }

    /// A fork's or side chat's conversation: what the thread's transcript keeps, copied into a new Pi session, which the
    /// new thread's harness takes as its history at its first start. Nil when nothing has been said.
    static func fork(sessionID: String, cwd: String, sessionsRoot: URL, home: URL) throws -> String? {
        guard let file = transcript(sessionID: sessionID, home: home), HarnessHistory.seed(transcript: file) != nil else { return nil }
        let child = UUID().uuidString.lowercased()
        guard try HarnessHistory.appendToPi(transcript: file, sessionID: child, cwd: cwd, sessionsRoot: sessionsRoot, model: nil) > 0 else { return nil }
        return child
    }

    /// Writes `session`'s instructions, the shared AGENTS.md and the thread rules, under `home`: the file, or nil when
    /// there is nothing to say. `threadRules` is whether the thread has the tools they speak of.
    static func instructionsFile(cwd: String, launch: AgentHarnessLaunch, threadRules: Bool, home: URL, session: String) throws -> URL? {
        var sections = [KestrelLaunch.instructions(cwd: cwd, instructionsDirectory: launch.instructionsDirectory, userHome: launch.userHome)]
        if threadRules { sections.append(KestrelLaunch.threadRules) }
        let prompt = sections.filter { !$0.isEmpty }.joined(separator: "\n\n")
        guard !prompt.isEmpty else { return nil }
        guard SkillsStore.isName(session) else { throw PiHomeError("Not a valid session id: \(session)") }
        let file = home.appendingPathComponent("prompts/\(session).md")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try PiHome.write(Data(prompt.utf8), to: file, mode: 0o600)
        return file
    }
}
