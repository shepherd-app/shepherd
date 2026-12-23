import Foundation
import ShepherdCore

/// MSP v1 config.mcpServers is a map, not a list. Only the adapter sees this JSON;
/// it goes to `muse serve` over stdin, not in argv, a settings file, or the shell's environment.
enum MuseTools {
    static let problemKey = "SHEPHERD_MUSE_TOOLS_PROBLEM"

    /// What trusting a thread's folder would start there. Muse starts Shepherd's tools only in a trusted folder, and trust
    /// also starts every server in the repo's `.mcp.json` files, which can't be turned off one by one.
    struct Folder {
        /// The servers Muse starts by itself, which must not be given to it again: a name twice refuses the session.
        var servers: Set<String> = []
        /// Why the folder isn't trusted, so its threads get no Shepherd tools; nil when it is.
        var problem: String?

        init(cwd: String, launch: AgentHarnessLaunch) {
            // As for pi: adding a space is the decision to run its configuration, but the home folder is no project.
            guard !PiLaunch.isHomeFolder(cwd, userHome: launch.userHome) else {
                problem = "Shepherd’s tools don’t work with Muse Code in the home folder. Start the thread in a space to use them."
                return
            }
            let names = Self.repoServers(cwd)
            if names.contains("shepherd") {
                problem = "Shepherd’s tools don’t work with Muse Code here, because this repo’s .mcp.json has a server named “shepherd”."
            } else if let other = names.subtracting(launch.mcp.repo).sorted().first {
                problem = "Shepherd’s tools don’t work with Muse Code here, because Muse Code would also start “\(other)” from this repo’s "
                    + ".mcp.json, which this thread may not use. To allow the repo’s servers, turn on Settings ▸ MCP servers ▸ "
                    + "Also use a repo’s .mcp.json, then start a new thread."
            } else { servers = names }
        }

        /// The servers in each `.mcp.json` from `cwd` up to its repository's root, or in `cwd` alone outside one. Muse leaves
        /// out those with `"enabled": false`, but not those with `"disabled": true`.
        static func repoServers(_ cwd: String) -> Set<String> {
            var folder = URL(fileURLWithPath: cwd).standardizedFileURL, folders = [folder]
            while !FileManager.default.fileExists(atPath: folder.appendingPathComponent(".git").path) {
                let up = folder.deletingLastPathComponent()
                guard up.path != folder.path else { folders = [folders[0]]; break }
                folder = up
                folders.append(folder)
            }
            return folders.reduce(into: []) { names, folder in
                for (name, entry) in KestrelMCP.serversIn(folder.appendingPathComponent(".mcp.json"))
                where (entry as? [String: Any])?["enabled"] as? Bool != false { names.insert(name) }
            }
        }
    }

    /// `key` is the model provider's variable that no server may inherit; nil for a harness that passes none.
    static func servers(agent: Agent, cwd: String, launch: AgentHarnessLaunch, withholding key: String? = "META_API_KEY",
                        except started: Set<String> = []) throws -> String {
        guard agent.sideChatOf == nil, agent.coordinatorFor == nil else { return "{}" }
        var servers = [String: MuseFrame]()
        var values = launch.mcp.environment
        values["HOME"] = launch.userHome
        func expand(_ text: String) -> String { KestrelMCP.expanded(text, from: values) }
        for argument in launch.mcp.arguments {
            guard let source = try JSONSerialization.jsonObject(with: Data(argument.utf8)) as? MuseFrame,
                  let name = source["name"] as? String, name.lowercased() != "shepherd",
                  !started.contains(where: { KestrelMCP.namespace($0) == KestrelMCP.namespace(name) }),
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
