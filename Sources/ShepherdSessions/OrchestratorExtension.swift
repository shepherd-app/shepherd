import Foundation
import ShepherdProtocol

/// Installs the bundled Orchestrator extension: the lead's tools (read the team, recall, assign, follow up,
/// review) or an engineer's (report progress and evidence), chosen by `SHEPHERD_ORCHESTRATOR_ROLE`.
/// It talks to the agent's usual extension socket (`SHEPHERD_SOCKET`, `SHEPHERD_AGENT_ID`).
public enum OrchestratorExtension {
    private static let entry = "shepherd-orchestrator.ts"
    private static let helpers = ["shepherd-lines.mjs"]

    public enum Role: String, Sendable { case lead, engineer }

    public static let roleKey = "SHEPHERD_ORCHESTRATOR_ROLE"

    /// The environment that turns the extension on for one role, beside the agent's socket and ID.
    public static func environment(role: Role) -> [String: String] { [roleKey: role.rawValue] }

    public static func installedPath() throws -> String {
        try installedPath(in: ShepherdPaths.supportDirectory(), snapshot: EmbeddedExtensions.snapshot)
    }

    static func installedPath(in directory: URL, snapshot: EmbeddedExtensions.Snapshot) throws -> String {
        for name in helpers {
            try snapshot.install(name, at: directory.appendingPathComponent(name))
        }
        // Don't publish the entry point until its import is installed.
        return try snapshot.install(entry, at: directory.appendingPathComponent(entry)).path
    }

    public static var extensionSource: String { EmbeddedExtensions.source(entry) }
}
