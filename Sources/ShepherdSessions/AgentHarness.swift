import Foundation
import ShepherdCore
import ShepherdProtocol

/// What a harness's launch reads, resolved by the host: the thread's model and thinking level (its own, else its
/// space's or the host's default), and where Shepherd's things are.
public struct AgentHarnessLaunch: Sendable {
    /// `provider/model`, as Shepherd's catalog names it; nil when nothing names one.
    public var model: String?
    public var thinking: ThinkingLevel?
    /// The user's home folder, which is no project.
    public var userHome: String
    /// The host's extension socket.
    public var socketPath: String
    /// Settings ▸ Instructions' files.
    public var instructionsDirectory: URL

    public init(model: String?, thinking: ThinkingLevel?, userHome: String, socketPath: String,
                instructionsDirectory: URL = ShepherdPaths.instructionsDirectory()) {
        self.model = model
        self.thinking = thinking
        self.userHome = userHome
        self.socketPath = socketPath
        self.instructionsDirectory = instructionsDirectory
    }
}

/// An agent harness other than pi that can run a thread (`SessionServer.harnesses`). Kestrel is the first.
///
/// The contract is the process its command starts: it serves one thread on stdin and stdout in the RPC wire pi speaks
/// (`RPCWire`: `get_state`, `get_messages` with a millisecond `timestamp` on every message, `prompt`, `abort`, and the
/// `agent_start` … `agent_settled` events), and reopens the same conversation when started again with the same session
/// id. A harness that speaks another protocol plugs in as an adapter process that translates to this one.
///
/// What pi's extensions do for a pi thread the host does for these from the wire alone: the thread's status is the
/// engine's runs, it wears its first message as its name, and its model and thinking level are kept in its agent record
/// and handed to each launch.
public protocol AgentHarness: Sendable {
    var id: AgentEngine { get }
    /// As the person reads it: "Kestrel".
    var name: String { get }
    /// Whether a new agent can start on this harness. One that can't starts on pi.
    func runs(_ config: NewAgentConfig) -> Bool
    /// The command that serves `agent`'s thread in `cwd`. What it throws is said in the thread as why it can't start.
    func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch) throws -> SessionCommand
}

public enum AgentHarnessLaunchLine {
    /// A line that starts nothing and says why, so the thread keeps its place with the reason
    /// (`NativeStartProblem.Kind.exited`, whose lines are the reason).
    public static func refused(_ reason: String) -> PiLaunch.Line {
        PiLaunch.Line(script: "print -r -u2 -- \(PiLaunch.quoted(reason)); exit \(PiLaunch.refusedExitCode)")
    }
}

/// Kestrel as a harness (`KestrelLaunch`).
public struct KestrelHarness: AgentHarness {
    public var engine: KestrelEngine

    public init(_ engine: KestrelEngine = .app) { self.engine = engine }

    public var id: AgentEngine { .kestrel }
    public var name: String { "Kestrel" }
    public func runs(_ config: NewAgentConfig) -> Bool { KestrelLaunch.runs(config) }

    public func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch) throws -> SessionCommand {
        try KestrelLaunch.command(for: agent, cwd: cwd, engine: engine, model: launch.model, thinking: launch.thinking,
                                  instructionsDirectory: launch.instructionsDirectory, userHome: launch.userHome,
                                  socketPath: launch.socketPath)
    }
}
