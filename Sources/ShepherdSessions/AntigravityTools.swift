import Foundation
import ShepherdCore

/// The MCP servers of an Antigravity thread in ACP's shape. They go to `agy acp` over stdin, never in argv or a file.
enum AntigravityTools {
    /// Muse Code's source and skips (`MuseTools.servers`), so a server's limits are never widened.
    static func servers(agent: Agent, cwd: String, launch: AgentHarnessLaunch,
                        bridgeExecutable: String? = Bundle.main.executablePath) throws -> String {
        let text = try MuseTools.servers(agent: agent, cwd: cwd, launch: launch, withholding: nil,
                                         bridgeExecutable: bridgeExecutable)
        let named = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: AntigravityFrame] ?? [:]
        let listed = named.sorted { $0.key < $1.key }.compactMap { acp($0.key, $0.value) }
        return String(decoding: try JSONSerialization.data(withJSONObject: listed, options: [.sortedKeys, .withoutEscapingSlashes]),
                      as: UTF8.self)
    }

    /// One server of an MSP map as ACP lists it.
    static func acp(_ name: String, _ server: AntigravityFrame) -> AntigravityFrame? {
        func pairs(_ value: Any?) -> [AntigravityFrame] {
            (value as? [String: String] ?? [:]).sorted { $0.key < $1.key }.map { ["name": $0.key, "value": $0.value] }
        }
        if let url = server["url"] as? String { return ["type": "http", "name": name, "url": url, "headers": pairs(server["headers"])] }
        guard let command = server["command"] as? String else { return nil }
        // A server runs as long as agy does: it must not inherit the scope of agy's commands.
        let env = pairs(server["env"]) + [["name": ThreadProcessSweep.bashKey, "value": ""]]
        return ["name": name, "command": command, "args": server["args"] as? [String] ?? [], "env": env]
    }
}
