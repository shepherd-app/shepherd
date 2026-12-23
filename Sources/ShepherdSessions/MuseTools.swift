import Foundation
import ShepherdCore

/// MSP v1 config.mcpServers is a map, not a list. Only the adapter sees this JSON;
/// it goes to `muse serve` over stdin, not in argv, a settings file, or the shell's environment.
enum MuseTools {
    /// The folder Muse sessions with Shepherd's tools sit in. Muse starts no MCP server, a session's own included, unless its
    /// folder is trusted, and in a trusted repo it also starts the repo's servers and hooks, which nothing can turn off. So
    /// Shepherd's own empty folder is what's trusted, and each turn names the thread's (`workspaceRoots`).
    static func privateFolder(in home: URL) throws -> URL {
        let folder = home.appendingPathComponent("workspace", isDirectory: true), git = folder.appendingPathComponent(".git", isDirectory: true)
        // As a repository of its own, it takes nothing from one the support folder may be in.
        for part in ["objects", "refs"] {
            try FileManager.default.createDirectory(at: git.appendingPathComponent(part), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        let head = git.appendingPathComponent("HEAD")
        if !FileManager.default.fileExists(atPath: head.path) { try Data("ref: refs/heads/main\n".utf8).write(to: head) }
        let others = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { ![".git", ".DS_Store"].contains($0) }
        guard others.isEmpty else {
            throw MuseFailure("Shepherd’s tools are off in Muse Code, because its folder should be empty and isn’t: \(folder.path)")
        }
        return folder
    }

    /// `key` is the model provider's variable that no server may inherit; nil for a harness that passes none.
    static func servers(agent: Agent, cwd: String, launch: AgentHarnessLaunch, withholding key: String? = "META_API_KEY") throws -> String {
        guard agent.sideChatOf == nil, agent.coordinatorFor == nil else { return "{}" }
        var servers = [String: MuseFrame]()
        var values = launch.mcp.environment
        values["HOME"] = launch.userHome
        func expand(_ text: String) -> String { KestrelMCP.expanded(text, from: values) }
        for argument in launch.mcp.arguments {
            guard let source = try JSONSerialization.jsonObject(with: Data(argument.utf8)) as? MuseFrame,
                  let name = source["name"] as? String, name.lowercased() != "shepherd",
                  // Stable MSP cannot enforce per-tool or loop write restrictions. Never widen access.
                  source["tools"] == nil, source["exclude"] == nil, source["readOnly"] == nil else { continue }
            if let address = source["url"] as? String {
                let headers = (source["headers"] as? [String: String] ?? [:]).mapValues(expand)
                servers[name] = ["transport": "streamableHttp", "mode": "optional", "url": expand(address), "headers": headers]
            } else if let words = source["command"] as? [String], !words.isEmpty {
                let directory = URL(fileURLWithPath: source["cwd"] as? String ?? cwd,
                                    relativeTo: URL(fileURLWithPath: cwd, isDirectory: true)).standardizedFileURL.path
                var env = (source["env"] as? [String: String] ?? [:]).filter { !$0.key.hasPrefix("SHEPHERD_") }.mapValues(expand)
                // Never let an external server inherit the model-provider key, even before the shell starts.
                if let key { env[key] = "" }
                // Settings' shell wrapper references its own variables by name, then unsets them before exec.
                let script = words.joined(separator: " ")
                for (name, value) in values where name.hasPrefix(MCPPiConfig.secretPrefix) && script.contains("${\(name)}") {
                    env[name] = value
                }
                // MSP has no cwd. Keep the folder and command as positional arguments, never shell source.
                let unset = key.map { "unset \($0); " } ?? ""
                let args = ["-c", unset + "cd -- \"$1\" || exit 1; shift; exec \"$@\"", "mcp", directory] + words
                servers[name] = ["transport": "stdio", "mode": "optional", "command": "/bin/sh", "args": args, "env": env]
            }
        }
        return String(decoding: try JSONSerialization.data(withJSONObject: servers, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
    }
}

/// The MCP peer is not the host's agent process. It never gets an extension socket or an agent ID.
/// The adapter forwards only registered calls on its own RPC channel, bound by SessionServer to its live session.
final class MuseToolRelay {
    typealias Sink = MuseBridge.Sink
    private var tools = [MuseFrame]()
    /// Each tool's MCP `_meta`, for a harness that reads one.
    var toolMeta: MuseFrame?
    private var calls = [String: Any]()
    private let host: Sink
    var reply: Sink?

    init(host: @escaping Sink) { self.host = host }

    func register(_ list: [MuseFrame]) {
        tools = list.compactMap { tool in
            guard let name = tool["name"] as? String, let schema = tool["parameters"] as? MuseFrame else { return nil }
            var listed: MuseFrame = ["name": name, "description": tool["description"] as? String ?? "", "inputSchema": schema]
            listed["_meta"] = toolMeta
            return listed
        }
    }

    func receive(_ frame: MuseFrame) throws {
        let params = frame["params"] as? MuseFrame ?? [:]
        let method = frame["method"] as? String
        if method == "notifications/cancelled", let target = params["requestId"] as? NSObject,
           let key = calls.first(where: { target.isEqual($0.value) })?.key {
            try cancel(key)
        }
        guard let id = frame["id"] else { return }
        func result(_ value: MuseFrame) throws { try reply?(["jsonrpc": "2.0", "id": id, "result": value]) }
        func error(_ code: Int, _ message: String) throws {
            try reply?(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
        }
        switch method {
        case "initialize":
            try result(["protocolVersion": params["protocolVersion"] as? String ?? "2024-11-05",
                        "capabilities": ["tools": MuseFrame()], "serverInfo": ["name": "shepherd", "version": "1"]])
        case "ping": try result([:])
        case "tools/list": try result(["tools": tools])
        case "tools/call":
            guard let name = params["name"] as? String, tools.contains(where: { $0["name"] as? String == name }) else {
                return try error(-32602, "Unknown Shepherd tool.")
            }
            let key = UUID().uuidString
            calls[key] = id
            try host(["type": "tool_request", "id": key, "toolName": name, "arguments": params["arguments"] as? MuseFrame ?? [:]])
        default: try error(-32601, "Method not found.")
        }
    }

    func answer(_ frame: MuseFrame) throws {
        guard let key = frame["id"] as? String, let id = calls.removeValue(forKey: key) else { return }
        let blocks = frame["content"] as? [MuseFrame] ?? [["type": "text", "text": frame["content"] as? String ?? ""]]
        let result: MuseFrame = ["content": blocks, "isError": frame["isError"] as? Bool ?? false]
        try reply?(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private func cancel(_ key: String) throws {
        calls[key] = nil
        try host(["type": "tool_cancel", "id": key])
    }

    func cancelAll(answerPeer: Bool = false) throws {
        for (key, id) in calls {
            try cancel(key)
            if answerPeer {
                let result = ShepherdToolServer.callResult([.text("The run was stopped.")], isError: true)
                try reply?(["jsonrpc": "2.0", "id": id, "result": result])
            }
        }
    }
}
