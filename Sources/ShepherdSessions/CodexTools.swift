import Foundation
import ShepherdCore
import ShepherdRemote

/// Settings ▸ Tools ▸ MCP servers as Codex's `config.mcp_servers` takes them. The map travels to the adapter in its
/// environment and to `codex app-server` over stdin, never in argv or a settings file.
enum CodexTools {
    static func servers(agent: Agent, cwd: String, launch: AgentHarnessLaunch,
                        bridgeExecutable: String? = Bundle.main.executablePath) throws -> String {
        guard agent.sideChatOf == nil, agent.coordinatorFor == nil else { return "{}" }
        var servers = [String: CodexFrame]()
        var values = launch.mcp.environment
        values["HOME"] = launch.userHome
        func expand(_ text: String) -> String { KestrelMCP.expanded(text, from: values) }
        for argument in launch.mcp.arguments {
            guard let source = try JSONSerialization.jsonObject(with: Data(argument.utf8)) as? CodexFrame,
                  let name = source["name"] as? String, name.lowercased() != "shepherd" else { continue }
            // Codex takes lists of exact names only. Anything it cannot hold leaves the server out: never widen access.
            guard var server = limits(source) else {
                ShepherdLog.info("MCP server \(name) is not given to \(agent.id): Codex can't hold its tool limits.")
                continue
            }
            if let address = source["url"] as? String {
                let url = expand(address)
                let headers = (source["headers"] as? [String: String] ?? [:]).mapValues(expand)
                if source["auth"] as? String == "host",
                   let signIn = launch.mcp.signIns[name],
                   let bridge = try MCPBridge.serverSpec(agentID: agent.id, name: name, url: url, headers: headers,
                                                         signIn: signIn, piHome: launch.piHome,
                                                         executable: bridgeExecutable) {
                    server["command"] = bridge.command
                    server["args"] = bridge.args
                    server["env"] = [String: String]()
                } else {
                    server["url"] = url
                    server["http_headers"] = headers
                }
            } else if let words = source["command"] as? [String], let command = words.first {
                var environment = (source["env"] as? [String: String] ?? [:])
                    .filter { !$0.key.hasPrefix("SHEPHERD_") }.mapValues(expand)
                // Settings' shell wrapper reads its own variables by name, then unsets them before exec.
                let script = words.joined(separator: " ")
                for (key, value) in values where key.hasPrefix(MCPPiConfig.secretPrefix) && script.contains("${\(key)}") {
                    environment[key] = value
                }
                server["command"] = command
                server["args"] = Array(words.dropFirst())
                server["env"] = environment
                server["cwd"] = URL(fileURLWithPath: source["cwd"] as? String ?? cwd,
                                    relativeTo: URL(fileURLWithPath: cwd, isDirectory: true)).standardizedFileURL.path
            } else {
                continue
            }
            servers[name] = server
        }
        return String(decoding: try JSONSerialization.data(withJSONObject: servers, options: [.sortedKeys, .withoutEscapingSlashes]),
                      as: UTF8.self)
    }

    /// A server's start as Codex takes it, with its tool limits; nil when Codex can't hold them.
    static func limits(_ source: CodexFrame) -> CodexFrame? {
        var server: CodexFrame = ["required": false]
        guard source["readOnly"] == nil else { return nil }
        for (given, taken) in [("tools", "enabled_tools"), ("exclude", "disabled_tools")] where source[given] != nil {
            guard let list = source[given] as? [String], list.allSatisfy(isExact) else { return nil }
            server[taken] = list
        }
        return server
    }

    private static func isExact(_ name: String) -> Bool { !name.contains { "*?[]{}".contains($0) } }

    /// Shepherd's own tools, on the adapter's private channel. Codex takes no transport or framing fields. Required, so a
    /// thread never runs without them; approved, so none asks; and patient, because one may wait on a person.
    static func shepherd(_ channel: MuseFrame) -> CodexFrame {
        var server: CodexFrame = ["required": true, "tool_timeout_sec": 86_400, "default_tools_approval_mode": "approve"]
        for key in ["command", "args", "env"] { server[key] = channel[key] }
        return server
    }
}
