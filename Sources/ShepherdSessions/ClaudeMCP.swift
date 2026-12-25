import Foundation
import ShepherdCore

enum ClaudeMCP {
    static func servers(agent: Agent, cwd: String, launch: AgentHarnessLaunch,
                        bridgeExecutable: String? = Bundle.main.executablePath) throws -> [String: Any] {
        guard agent.sideChatOf == nil, agent.coordinatorFor == nil, !launch.context.readOnly else { return [:] }
        var servers = [String: Any]()
        var values = launch.mcp.environment
        values["HOME"] = launch.userHome
        func expand(_ text: String) -> String { KestrelMCP.expanded(text, from: values) }
        for argument in launch.mcp.arguments {
            guard let source = try JSONSerialization.jsonObject(with: Data(argument.utf8)) as? [String: Any],
                  let name = source["name"] as? String, name.lowercased() != "shepherd",
                  // Claude Code can't enforce tool filters or a loop step's write restrictions. Never widen access.
                  HarnessMCP.unlimited(source) else { continue }
            // Claude also interpolates config variables, before applying a server's env overrides.
            func usesProviderKey(_ text: String) -> Bool {
                text.contains("${ANTHROPIC_API_KEY") || text.contains("${CLAUDE_CODE_OAUTH_TOKEN")
            }
            if let address = source["url"] as? String {
                let headers = (source["headers"] as? [String: String] ?? [:]).mapValues(expand)
                let url = expand(address)
                guard !usesProviderKey(url), !headers.values.contains(where: usesProviderKey) else { continue }
                if source["auth"] as? String == "host",
                   let signIn = launch.mcp.signIns[name],
                   let bridge = try MCPBridge.serverSpec(agentID: agent.id, name: name, url: url, headers: headers,
                                                         signIn: signIn, piHome: launch.piHome,
                                                         executable: bridgeExecutable) {
                    servers[name] = ["type": "stdio", "command": bridge.command, "args": bridge.args,
                                     "env": ["ANTHROPIC_API_KEY": "", "CLAUDE_CODE_OAUTH_TOKEN": ""]] as [String: Any]
                } else {
                    servers[name] = ["type": "http", "url": url, "headers": headers] as [String: Any]
                }
            } else if let words = source["command"] as? [String], !words.isEmpty {
                let directory = URL(fileURLWithPath: source["cwd"] as? String ?? cwd,
                                    relativeTo: URL(fileURLWithPath: cwd, isDirectory: true)).standardizedFileURL.path
                var env = (source["env"] as? [String: String] ?? [:]).filter { !$0.key.hasPrefix("SHEPHERD_") }.mapValues(expand)
                env["ANTHROPIC_API_KEY"] = ""
                env["CLAUDE_CODE_OAUTH_TOKEN"] = ""
                // Settings' wrapper expands only its own secrets, then unsets them before exec.
                let script = words.joined(separator: " ")
                for (key, value) in values where key.hasPrefix(MCPPiConfig.secretPrefix) && script.contains("${\(key)}") {
                    env[key] = value
                }
                // Keep the working directory and all server words out of the shell source.
                let wrapper = "unset ANTHROPIC_API_KEY CLAUDE_CODE_OAUTH_TOKEN; cd -- \"$1\" || exit 1; shift; exec \"$@\""
                let args = ["-c", wrapper, "mcp", directory] + words
                guard !args.contains(where: usesProviderKey), !env.values.contains(where: usesProviderKey) else { continue }
                servers[name] = ["type": "stdio", "command": "/bin/sh", "args": args, "env": env] as [String: Any]
            }
        }
        return servers
    }
}
