import Foundation
import ShepherdCore

/// The conversation "Fork as new agent" starts from: a copy of a finished helper's, in its own harness's format.
public enum SubagentFork {
    public static let refusal = "This helper’s harness can’t be forked."

    /// `model` is the run's, which names its harness.
    public static func supports(_ model: String?) -> Bool {
        [.pi, .kestrel].contains(AgentEngine.parse(model ?? "").engine)
    }

    /// The new session's id. `file` is the run's published session file. Blocking for a Kestrel run.
    public static func session(model: String?, file: String, cwd: String, sessionsRoot: URL, kestrel: KestrelEngine) throws -> String {
        guard supports(model) else { throw PiSessionFile.ForkFailure(message: refusal) }
        guard AgentEngine.parse(model ?? "").engine == .kestrel else {
            return try PiSessionFile.fork(sessionFile: file, cwd: cwd, sessionsRoot: sessionsRoot)
        }
        // A Kestrel helper publishes its transcript; the conversation is the session beside it.
        let session = URL(fileURLWithPath: file).deletingPathExtension().appendingPathExtension(KestrelSessionFile.sessionExtension)
        guard FileManager.default.fileExists(atPath: session.path) else {
            throw PiSessionFile.ForkFailure(message: "The subagent's session file is missing.")
        }
        let id = UUID().uuidString.lowercased()
        _ = try KestrelSessionFile.copy(engine: kestrel, file: session, as: id, to: cwd)
        return id
    }
}
