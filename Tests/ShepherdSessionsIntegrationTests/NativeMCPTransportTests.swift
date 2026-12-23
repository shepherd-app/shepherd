import Foundation
import Testing
import ShepherdTestSupport
@testable import ShepherdSessions

@Suite("MCP transport without pi", .integrationTimeLimit)
struct NativeMCPTransportTests {
    @Test func stdioListAndCallUseOnlyConfiguredCommand() async throws {
        let root = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let setup = PiSetup(engine: .missing(app: root), home: root, userHome: root.path)
        let script = #"""
        read -r init || exit 1
        echo '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-06-18"}}'
        read -r ready || exit 1
        read -r action || exit 1
        case "$action" in
          *list*) echo '{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"metric"}]}}' ;;
          *call*) echo '{"jsonrpc":"2.0","id":2,"result":{"structuredContent":{"count":17}}}' ;;
        esac
        """#
        let document = ["mcpServers": ["example-server": ["command": "/bin/sh", "args": ["-c", script]]]] as [String: Any]
        try JSONSerialization.data(withJSONObject: document).write(to: setup.files.mcpConfig)
        let report = try await NativeMCP.list(home: setup.files, environment: [:], timeout: 5)
        let rootObject = try JSONSerialization.jsonObject(with: Data(report.utf8)) as? [String: Any]
        let row = try #require((rootObject?["servers"] as? [[String: Any]])?.first)
        #expect(row["state"] as? String == "connected")
        #expect(row["tools"] as? [String] == ["metric"])
        let result = try await LoopMCP.bridge(setup)(.init(server: "example_server", tool: "metric", arguments: Data("{}".utf8)),
                                                     .init(directory: root.path, space: root.path))
        #expect(try LoopMCP.number(in: result, path: "count") == 17)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("shepherd-loop-mcp.mjs").path))
    }

    @Test func stdioServersStartWithTheLoginShellsPathAndVariables() async throws {
        let root = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let setup = PiSetup(engine: .missing(app: root), home: root, userHome: root.path)
        let bin = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let program = bin.appendingPathComponent("fixture-mcp-server")
        try #"""
        #!/bin/sh
        [ "$TOKEN" = example ] || exit 1
        read -r init || exit 1
        echo '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-06-18"}}'
        read -r ready || exit 1
        read -r action || exit 1
        case "$action" in
          *list*) echo '{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"metric"}]}}' ;;
          *call*) echo '{"jsonrpc":"2.0","id":2,"result":{"structuredContent":{"count":17}}}' ;;
        esac
        """#.write(to: program, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: program.path)
        let document = ["mcpServers": ["sample": ["command": "fixture-mcp-server", "env": ["TOKEN": "${FIXTURE_LOGIN_TOKEN}"]]]] as [String: Any]
        try JSONSerialization.data(withJSONObject: document).write(to: setup.files.mcpConfig)
        let shell = ["PATH": "\(bin.path):/usr/bin:/bin", "FIXTURE_LOGIN_TOKEN": "example"]
        try await LoginShell.$suppliedEnvironment.withValue(shell) {
            let report = try await NativeMCP.list(home: setup.files, environment: [:], timeout: 5)
            let rootObject = try JSONSerialization.jsonObject(with: Data(report.utf8)) as? [String: Any]
            let row = try #require((rootObject?["servers"] as? [[String: Any]])?.first)
            #expect(row["state"] as? String == "connected")
            let result = try await LoopMCP.bridge(setup)(.init(server: "sample", tool: "metric", arguments: Data("{}".utf8)),
                                                         .init(directory: root.path, space: root.path))
            #expect(try LoopMCP.number(in: result, path: "count") == 17)
        }
    }

    @Test func httpUsesSharedSignInSessionAndStreamedResult() async throws {
        let root = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let setup = PiSetup(engine: .missing(app: root), home: root, userHome: root.path)
        let server = try LoopbackServer { fd in
            guard let request = LoopbackServer.readHead(fd) else { return }
            let headers = request.head.lowercased().components(separatedBy: "\r\n")
            guard headers.contains("authorization: bearer example"),
                  let length = headers.first(where: { $0.hasPrefix("content-length: ") }).flatMap({ Int($0.dropFirst(16)) }),
                  let rest = LoopbackServer.readExactly(fd, length - request.rest.count) else { return }
            let body = String(decoding: request.rest + rest, as: UTF8.self)
            let response: String
            if body.contains("initialized") {
                response = "HTTP/1.1 202 Accepted\r\nContent-Length: 0\r\n\r\n"
            } else if body.contains("initialize") {
                response = "HTTP/1.1 200 OK\r\nMcp-Session-Id: fixture\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n"
                    + #"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-06-18"}}"#
            } else {
                guard headers.contains("mcp-session-id: fixture") else { return }
                response = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n"
                    + #"data: {"jsonrpc":"2.0","id":2,"result":{"structuredContent":{"count":24}}}"# + "\r\n\r\n"
            }
            LoopbackServer.writeAll(fd, Data(response.utf8))
        }
        defer { server.stop() }
        let url = "http://127.0.0.1:\(server.port)/mcp"
        try JSONSerialization.data(withJSONObject: ["mcpServers": ["sample": ["url": url, "timeout": 5]]]).write(to: setup.files.mcpConfig)
        try NativeMCPStore(home: root).write(Data(#"{"tokens":{"access_token":"example"}}"#.utf8), for: .init(name: "sample", url: url))
        let result = try await LoopMCP.bridge(setup)(.init(server: "sample", tool: "metric", arguments: Data("{}".utf8)),
                                                     .init(directory: root.path, space: root.path))
        #expect(try LoopMCP.number(in: result, path: "count") == 24)
    }
}
