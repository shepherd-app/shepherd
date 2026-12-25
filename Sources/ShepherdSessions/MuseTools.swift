import CryptoKit
import Darwin
import Foundation
import ShepherdCore

/// MSP v1 config.mcpServers is a map, not a list. Only the adapter sees this JSON;
/// it goes to `muse serve` over stdin, not in argv, a settings file, or the shell's environment.
enum MuseTools {
    /// Muse Code starts no MCP server, a session's own included, unless its folder is trusted, and in a trusted repo it also
    /// starts the repo's servers and hooks, which nothing can turn off. So a session sits in a folder of Shepherd's, which is
    /// what's trusted, and each turn names the thread's (`workspaceRoots`). There is one for each folder threads work in,
    /// as Muse Code keys its private notes by the session's folder.
    static func workspaceName(_ cwd: String) -> String {
        // Composed, as a link's target reads back decomposed.
        String(SHA256.hash(data: Data(cwd.precomposedStringWithCanonicalMapping.utf8)).map { String(format: "%02x", $0) }.joined().prefix(16))
    }

    static func folder(_ name: String, in home: URL) -> URL {
        home.appendingPathComponent("workspaces", isDirectory: true).appendingPathComponent(name, isDirectory: true)
    }

    /// Makes what's missing of the folder and locks it: a session in it can write there without asking. `.agents/memory`
    /// links to the thread's folder's; Muse Code 1.5's memory tools don't follow a link, so the thread is told to keep
    /// project notes there as files. Throws when the folder can't be made;
    /// `problem` says it holds something Shepherd didn't put there, so it mustn't be trusted.
    static func workspace(_ name: String, in home: URL, cwd: String) throws -> (folder: URL, problem: String?) {
        let manager = FileManager.default, folder = Self.folder(name, in: home), all = folder.deletingLastPathComponent()
        try manager.createDirectory(at: all, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Two threads can start at once, and one mustn't lock the folder while the other is still filling it.
        let lock = Darwin.open(all.path, O_RDONLY | O_CLOEXEC)
        guard lock >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(lock) }
        guard flock(lock, LOCK_EX) == 0 else { throw CocoaError(.fileWriteUnknown) }

        // None of these follow a link.
        func kind(_ url: URL) -> FileAttributeType? { (try? manager.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType }
        func allow(_ mode: Int, _ url: URL) throws { try manager.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path) }
        let git = folder.appendingPathComponent(".git", isDirectory: true), head = git.appendingPathComponent("HEAD")
        let agents = folder.appendingPathComponent(".agents", isDirectory: true), memory = agents.appendingPathComponent("memory")
        let ref = Data("ref: refs/heads/main\n".utf8)
        if kind(folder) == nil { try manager.createDirectory(at: folder, withIntermediateDirectories: false) }
        guard kind(folder) == .typeDirectory else { throw CocoaError(.fileWriteFileExists) }
        defer { for directory in [folder, git, agents] where kind(directory) == .typeDirectory { try? allow(0o500, directory) } }
        // As a repository of its own, it takes nothing from one the support folder may be in.
        for directory in [git, git.appendingPathComponent("objects"), git.appendingPathComponent("refs"), agents] {
            let parent = directory.deletingLastPathComponent()
            guard kind(directory) == nil, kind(parent) == .typeDirectory else { continue }
            try allow(0o700, parent)
            try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        }
        if kind(git) == .typeDirectory {
            if kind(head) == nil { try allow(0o700, git) }
            if kind(head) == nil || kind(head) == .typeRegular && (try? Data(contentsOf: head)) != ref { try ref.write(to: head) }
        }
        // A thread that moved resumes in the folder it started in, which only that folder's own path can link.
        if name == workspaceName(cwd), kind(agents) == .typeDirectory, kind(memory) == nil {
            try allow(0o700, agents)
            try manager.createSymbolicLink(atPath: memory.path, withDestinationPath: (cwd as NSString).appendingPathComponent(memoryPath))
        }

        func holdsOnly(_ expected: Set<String>, _ directory: URL) throws -> Bool {
            try kind(directory) == .typeDirectory
                && manager.contentsOfDirectory(atPath: directory.path).allSatisfy { expected.contains($0) || $0 == ".DS_Store" }
        }
        var linked = kind(memory) == nil
        if let target = try? manager.destinationOfSymbolicLink(atPath: memory.path), target.hasSuffix("/" + memoryPath) {
            linked = workspaceName(((target as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent) == name
        }
        let clean = try holdsOnly([".git", ".agents"], folder) && holdsOnly(["HEAD", "objects", "refs"], git)
            && kind(head) == .typeRegular && kind(git.appendingPathComponent("objects")) == .typeDirectory
            && kind(git.appendingPathComponent("refs")) == .typeDirectory && holdsOnly(["memory"], agents) && linked
        return (folder, clean ? nil : "Shepherd’s tools are off in Muse Code, because its folder holds something Shepherd didn’t put there: \(folder.path)")
    }

    /// Where Muse Code keeps project memory, under a session's folder.
    static let memoryPath = ".agents/memory"

    /// `key` is the model provider's variable that no server may inherit; nil for a harness that passes none.
    static func servers(agent: Agent, cwd: String, launch: AgentHarnessLaunch, withholding key: String? = "META_API_KEY",
                        bridgeExecutable: String? = Bundle.main.executablePath) throws -> String {
        guard agent.sideChatOf == nil, agent.coordinatorFor == nil else { return "{}" }
        var servers = [String: MuseFrame]()
        var values = launch.mcp.environment
        values["HOME"] = launch.userHome
        func expand(_ text: String) -> String { KestrelMCP.expanded(text, from: values) }
        for argument in launch.mcp.arguments {
            guard let source = try JSONSerialization.jsonObject(with: Data(argument.utf8)) as? MuseFrame,
                  let name = source["name"] as? String, name.lowercased() != "shepherd",
                  // Stable MSP cannot enforce per-tool or loop write restrictions. Never widen access.
                  HarnessMCP.unlimited(source) else { continue }
            if let address = source["url"] as? String {
                let url = expand(address)
                let headers = (source["headers"] as? [String: String] ?? [:]).mapValues(expand)
                if source["auth"] as? String == "host",
                   let signIn = launch.mcp.signIns[name],
                   let bridge = try MCPBridge.serverSpec(agentID: agent.id, name: name, url: url, headers: headers,
                                                         signIn: signIn, piHome: launch.piHome,
                                                         executable: bridgeExecutable) {
                    let env: [String: String] = key.map { [$0: ""] } ?? [:]
                    servers[name] = ["transport": "stdio", "mode": "optional",
                                     "command": bridge.command, "args": bridge.args, "env": env]
                } else {
                    servers[name] = ["transport": "streamableHttp", "mode": "optional", "url": url, "headers": headers]
                }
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
    private var calls = [String: Any]()
    private let host: Sink
    var reply: Sink?

    init(host: @escaping Sink) { self.host = host }

    func register(_ list: [MuseFrame]) {
        tools = list.compactMap { tool in
            guard let name = tool["name"] as? String, let schema = tool["parameters"] as? MuseFrame else { return nil }
            return ["name": name, "description": tool["description"] as? String ?? "", "inputSchema": schema]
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
