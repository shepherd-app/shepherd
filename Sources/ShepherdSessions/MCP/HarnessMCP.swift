// What a thread on another harness says of the MCP servers it has no use of.

import Foundation
import ShepherdCore

enum HarnessMCP {
    /// A sentence for each server of a thread's launch that `engine` leaves out, or can't sign in to. It only says so:
    /// what each harness is given is its own translation's (`MuseTools`, `ClaudeMCP`, `CodexTools`).
    static func unusable(_ engine: AgentEngine, name: String, launch: KestrelMCP.Servers, piHome: URL) -> [String] {
        // Kestrel holds a server's limits and the host signs it in.
        guard [.muse, .claude, .codex, .antigravity].contains(engine) else { return [] }
        return launch.arguments.compactMap { argument in
            guard let source = (try? JSONSerialization.jsonObject(with: Data(argument.utf8))) as? [String: Any],
                  let server = source["name"] as? String, server.lowercased() != "shepherd" else { return nil }
            let left = "The MCP server \(server) is off in this thread: \(name) can’t "
            if engine == .codex ? CodexTools.limits(source) == nil : !unlimited(source) {
                return left + (source["readOnly"] == nil ? "hold it to the tools chosen for it." : "hold it to reading only, as this loop step must.")
            }
            guard let signIn = launch.signIns[server], MCPOAuth.Store(signIn, piHome: piHome).signedIn() else { return nil }
            return "\(name) can’t use Shepherd’s sign-in for the MCP server \(server), so its tools may be missing here."
        }
    }

    /// Whether a server has no chosen tools and no loop step's write limit, which most harnesses can't hold.
    static func unlimited(_ source: [String: Any]) -> Bool {
        source["tools"] == nil && source["exclude"] == nil && source["readOnly"] == nil
    }
}
