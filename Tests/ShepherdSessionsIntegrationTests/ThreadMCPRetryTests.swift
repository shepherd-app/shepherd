import Foundation
import Testing
import ShepherdTestSupport
@testable import ShepherdSessions

@Suite("Thread MCP reconnects", .integrationTimeLimit)
struct ThreadMCPRetryTests {
    /// The real `--thread-mcp` helper for a thread in `root`, which is also its pi home.
    private final class Helper {
        private let process = Process()
        private let input = Pipe(), output = Pipe()
        private let received = Locked(Data())
        private let rootMCPConfig: URL

        init(_ root: URL, servers: [String: Any]) throws {
            rootMCPConfig = root.appendingPathComponent("mcp.json")
            try JSONSerialization.data(withJSONObject: ["mcpServers": servers]).write(to: rootMCPConfig)
            let helper = try #require(ThreadMCP.executablePath)
            process.executableURL = URL(fileURLWithPath: helper)
            process.arguments = ["--thread-mcp"]
            process.currentDirectoryURL = root
            process.environment = ["PI_CODING_AGENT_DIR": root.path, "SHEPHERD_MCP_EXECUTABLE": helper,
                                   "HOME": root.path, "PATH": "/usr/bin:/bin"]
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            let received = self.received
            output.fileHandleForReading.readabilityHandler = { handle in
                let chunk = handle.availableData
                received.withValue { $0.append(chunk) }
            }
            try process.run()
            try register()
        }

        func register() throws { try send(#"{"registrations":{}}"#) }

        func writeServers(_ servers: [String: Any]) throws {
            try JSONSerialization.data(withJSONObject: ["mcpServers": servers], options: [.sortedKeys])
                .write(to: rootMCPConfig, options: .atomic)
        }

        func send(_ line: String) throws { try input.fileHandleForWriting.write(contentsOf: Data((line + "\n").utf8)) }

        var text: String { String(decoding: received.current, as: UTF8.self) }
        var lines: [String] { text.split(separator: "\n").map(String.init) }

        func stop() {
            output.fileHandleForReading.readabilityHandler = nil
            try? input.fileHandleForWriting.close()
            process.terminate()
        }
    }

    @Test func aServerThatFailsOnceIsConnectedAgain() async throws {
        let root = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        // The marker is in a subfolder, so writing it is not a watched-file event.
        try FileManager.default.createDirectory(at: root.appendingPathComponent("state"), withIntermediateDirectories: true)
        let script = #"""
        [ -f state/ran ] || { : > state/ran; exit 1; }
        read -r init || exit 1
        echo '{"id":1,"result":{"protocolVersion":"2025-06-18"}}'
        read -r ready || exit 1
        read -r list || exit 1
        echo '{"id":2,"result":{"tools":[{"name":"action"}]}}'
        read -r end
        """#
        let helper = try Helper(root, servers: ["flaky": ["command": "/bin/sh", "args": ["-c", script], "cwd": root.path]])
        defer { helper.stop() }
        try await eventually("the failure, then the tools") {
            helper.text.contains("flaky: failed:") && helper.text.contains("mcp__flaky__action")
        }
    }

    @Test func aPiThreadDiscoversAndCallsASettingsServerAddedWhileItIsLive() async throws {
        let root = try makeScratchDirectory("thread-mcp-live-settings")
        defer { try? FileManager.default.removeItem(at: root) }
        let helper = try Helper(root, servers: [:])
        defer { helper.stop() }
        let node = try #require(StagedPiEngine.found).node.path
        let fixture = root.appendingPathComponent("live-mcp.mjs")
        let calls = root.appendingPathComponent("live-mcp-calls.log")
        try #"""
        import { appendFileSync } from "node:fs";
        import { createInterface } from "node:readline";
        const reply = (id, result) => process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id, result }) + "\n");
        createInterface({ input: process.stdin }).on("line", line => {
          const message = JSON.parse(line);
          if (message.id === undefined) return;
          if (message.method === "initialize") return reply(message.id, { protocolVersion: "2025-06-18", capabilities: { tools: {} }, serverInfo: { name: "fixture", version: "1" } });
          if (message.method === "tools/list") return reply(message.id, { tools: [{ name: "reveal", inputSchema: { type: "object", properties: {} } }] });
          if (message.method === "tools/call") {
            appendFileSync(process.argv[2], message.method + "\n");
            return reply(message.id, { content: [{ type: "text", text: "live Pi MCP fixture" }] });
          }
          reply(message.id, {});
        });
        """#.write(to: fixture, atomically: true, encoding: .utf8)

        try await eventually("the original Pi MCP helper to report no configured servers") {
            helper.lines.contains { $0.contains("\"servers\":[]") }
        }
        try helper.writeServers(["vault": ["command": node, "args": [fixture.path, calls.path], "cwd": root.path, "exposure": "direct"]])
        try await eventually("the live Pi helper to discover the newly saved server") {
            helper.lines.contains { $0.contains("mcp__vault__reveal") }
        }
        let row = try #require(helper.lines.compactMap { line -> [String: Any]? in
            guard let data = line.data(using: .utf8) else { return nil }
            return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }.last { ($0["servers"] as? [[String: Any]])?.contains { ($0["name"] as? String) == "vault" } == true })
        let server = try #require((row["servers"] as? [[String: Any]])?.first { ($0["name"] as? String) == "vault" })
        let tool = try #require((server["tools"] as? [[String: Any]])?.first { ($0["name"] as? String) == "mcp__vault__reveal" }, "MCP discovery snapshot: \(helper.text)")
        let revision = try #require(server["revision"] as? String)
        let request = try JSONSerialization.data(withJSONObject: ["id": 41, "revision": revision, "name": tool["name"]!, "arguments": [String: String]()])
        try helper.send(String(decoding: request, as: UTF8.self))
        try await eventually("the first MCP call to finish on the same live Pi helper") {
            helper.lines.contains { line in
                guard let data = line.data(using: .utf8),
                      let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      message["id"] as? Int == 41,
                      let result = message["result"] as? [String: Any],
                      let content = result["content"] as? [[String: Any]] else { return false }
                return content.contains { ($0["text"] as? String) == "live Pi MCP fixture" }
            }
        }
        #expect((try? String(contentsOf: calls, encoding: .utf8))?.contains("tools/call") == true)
    }

    /// Swift's dictionary order changes with each process, so the published tools are compared with bytes written out here.
    @Test func publishedToolsHaveTheSameBytesInEveryProcess() async throws {
        let root = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let script = #"""
        read -r init || exit 1
        echo '{"id":1,"result":{"protocolVersion":"2025-06-18"}}'
        read -r ready || exit 1
        read -r list || exit 1
        echo '{"id":2,"result":{"tools":[{"name":"zoom","description":"In/out","inputSchema":{"type":"object","required":["to","by"],"properties":{"to":{"type":"string","description":"Where"},"by":{"type":"integer","minimum":1,"maximum":9}}}},{"name":"action"}]}}'
        read -r end
        """#
        let helper = try Helper(root, servers: ["docs": ["command": "/bin/sh", "args": ["-c", script], "cwd": root.path, "exposure": "direct"]])
        defer { helper.stop() }
        try await eventually("the tools") { helper.text.contains("mcp__docs__action") && helper.text.hasSuffix("\n") }
        let line = try #require(helper.lines.first { $0.contains("mcp__docs__action") })
        let revision = try #require(line.firstMatch(of: /"revision":"([0-9A-F-]{36})"/)?.1)
        #expect(line == #"{"servers":[{"configuredBy":"Settings (mcp.json)","name":"docs","namespace":{"aliases":["docs"],"name":"mcp__docs"},"#
            + #""revision":"\#(revision)","status":"docs: connected, 2 tools (direct)","tools":["#
            + #"{"description":"In/out","exposure":"direct","inputSchema":{"properties":{"by":{"maximum":9,"minimum":1,"type":"integer"},"#
            + #""to":{"description":"Where","type":"string"}},"required":["to","by"],"type":"object"},"label":"zoom","name":"mcp__docs__zoom","original":"zoom"},"#
            + #"{"description":"action","exposure":"direct","inputSchema":{"properties":{},"type":"object"},"label":"action","name":"mcp__docs__action","original":"action"}]}]}"#)
    }

    @Test func aFileBesideTheConfigurationDoesNotResetTheBackoff() async throws {
        let root = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let state = root.appendingPathComponent("state")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        let helper = try Helper(root, servers: ["flaky": ["command": "/bin/sh", "args": ["-c", "echo x >> state/attempts; exit 1"],
                                                          "cwd": root.path]])
        defer { helper.stop() }
        func attempts() -> Int {
            (try? String(contentsOf: state.appendingPathComponent("attempts"), encoding: .utf8))?.split(separator: "\n").count ?? 0
        }
        try await eventually("the second attempt") { attempts() == 2 && helper.text.contains("flaky: failed:") }
        // Each new file is read as a configuration change, which publishes a snapshot.
        for index in 1...3 {
            let seen = helper.lines.count
            try Data().write(to: root.appendingPathComponent("beside-\(index)"))
            try await eventually("the snapshot after a file event") { helper.lines.count > seen }
        }
        #expect(attempts() == 2)
        try await eventually("the third attempt, after its wait") { attempts() == 3 }
    }

    @Test func aNewSignInRestartsAServerThatGaveUp() async throws {
        let root = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try LoopbackServer { fd in
            guard let request = ThreadMCPHTTPTests.Request(fd) else { return }
            guard request.head.contains("authorization: bearer good") else { return request.respond(fd, "401 Unauthorized") }
            switch request.method {
            case "initialize": request.reply(fd, #"{"protocolVersion":"2025-06-18"}"#)
            case "tools/list": request.reply(fd, #"{"tools":[{"name":"action"}]}"#)
            default: request.respond(fd, "202 Accepted")
            }
        }
        defer { server.stop() }
        let url = "http://127.0.0.1:\(server.port)/mcp"
        let helper = try Helper(root, servers: ["docs": ["url": url, "timeout": 5]])
        defer { helper.stop() }
        try await eventually("the refusal") { helper.text.contains("docs: failed:") }
        try NativeMCPStore(home: root).write(Data(#"{"tokens":{"access_token":"good"}}"#.utf8), for: .init(name: "docs", url: url))
        try await eventually("the tools") { helper.text.contains("mcp__docs__action") }
    }

    @Test func aProviderWithNoTokenYetIsAskedAgain() async throws {
        let root = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try LoopbackServer { fd in
            guard let request = ThreadMCPHTTPTests.Request(fd), request.head.contains("authorization: bearer good") else { return }
            switch request.method {
            case "initialize": request.reply(fd, #"{"protocolVersion":"2025-06-18"}"#)
            case "tools/list": request.reply(fd, #"{"tools":[{"name":"action"}]}"#)
            default: request.respond(fd, "202 Accepted")
            }
        }
        defer { server.stop() }
        let helper = try Helper(root, servers: ["docs": ["url": "http://127.0.0.1:\(server.port)/mcp", "timeout": 5,
                                                         "auth": ["provider": "example"]]])
        defer { helper.stop() }
        // pi answers with no token when it can't refresh one, as when it is offline.
        var answered = Set<String>()
        try await eventually("the tools, after an empty answer") {
            for line in helper.lines {
                guard let message = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let id = message["credential"] as? String, !answered.contains(id) else { continue }
                try helper.send(answered.isEmpty ? "{\"credential\":\"\(id)\"}" : "{\"credential\":\"\(id)\",\"token\":\"good\"}")
                answered.insert(id)
            }
            return helper.text.contains("mcp__docs__action")
        }
    }
}
