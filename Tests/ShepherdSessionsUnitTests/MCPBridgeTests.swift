import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions

@Suite("MCP web sign-in bridge across harnesses")
struct MCPBridgeTests {
    private static let secretAccessToken = "secret-oauth-access-token-do-not-leak"
    private static let secretRefreshToken = "secret-oauth-refresh-token-do-not-leak"

    private func makeFixture() throws -> (root: URL, piHome: URL, agent: Agent, launch: AgentHarnessLaunch) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("shepherd-mcp-bridge-\(UUID().uuidString)", isDirectory: true)
        let piHome = root.appendingPathComponent("pi", isDirectory: true)
        try FileManager.default.createDirectory(at: piHome, withIntermediateDirectories: true)

        let url = "https://docs.example.invalid/mcp"
        let authJSON = """
        {"mcp__docs|\(url)":{"tokens":{"access_token":"\(Self.secretAccessToken)","refresh_token":"\(Self.secretRefreshToken)"},"tokensExpireAt":4102444800000}}
        """
        try Data(authJSON.utf8).write(to: piHome.appendingPathComponent("mcp-auth.json"))

        var mcp = KestrelMCP.Servers()
        let arg = try JSONSerialization.data(withJSONObject: [
            "name": "docs",
            "url": url,
            "auth": "host",
            "headers": ["X-Custom": "1"]
        ] as [String: Any])
        mcp.arguments = [String(decoding: arg, as: UTF8.self)]
        mcp.signIns["docs"] = KestrelMCP.SignIn(name: "docs", url: url)

        let agent = Agent(name: "bridge-test", spaceID: SpaceID(), tabID: TabID())
        var launch = AgentHarnessLaunch(
            model: "fixture/model",
            thinking: nil,
            userHome: root.path,
            socketPath: root.appendingPathComponent("host.sock").path,
            instructionsDirectory: root
        )
        launch.mcp = mcp
        launch.piHome = piHome
        return (root, piHome, agent, launch)
    }

    @Test func allFourHarnessesEmitTokenFreeStdioBridge() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let fakeExe = "/opt/shepherd/Shepherd"

        // 1. Codex
        let codexJSON = try CodexTools.servers(agent: fixture.agent, cwd: fixture.root.path, launch: fixture.launch, bridgeExecutable: fakeExe)
        #expect(!codexJSON.contains(Self.secretAccessToken))
        #expect(!codexJSON.contains(Self.secretRefreshToken))
        let codexMap = try #require(JSONSerialization.jsonObject(with: Data(codexJSON.utf8)) as? [String: [String: Any]])
        let codexDocs = try #require(codexMap["docs"])
        #expect(codexDocs["command"] as? String == fakeExe)
        let codexArgs = try #require(codexDocs["args"] as? [String])
        #expect(codexArgs.first == MCPBridge.argument && codexArgs.count == 2)
        #expect(codexDocs["url"] == nil)

        // Verify the persisted 0600 bridge config file itself holds no OAuth tokens.
        let configData = try Data(contentsOf: URL(fileURLWithPath: codexArgs[1]))
        let configText = String(decoding: configData, as: UTF8.self)
        #expect(!configText.contains(Self.secretAccessToken))
        #expect(!configText.contains(Self.secretRefreshToken))
        let decodedConfig = try JSONDecoder().decode(MCPBridge.Config.self, from: configData)
        #expect(decodedConfig.url == "https://docs.example.invalid/mcp")

        // 2. Claude Code
        let claudeMap = try ClaudeMCP.servers(agent: fixture.agent, cwd: fixture.root.path, launch: fixture.launch, bridgeExecutable: fakeExe)
        let claudeData = try JSONSerialization.data(withJSONObject: claudeMap)
        let claudeText = String(decoding: claudeData, as: UTF8.self)
        #expect(!claudeText.contains(Self.secretAccessToken))
        #expect(!claudeText.contains(Self.secretRefreshToken))
        let claudeDocs = try #require(claudeMap["docs"] as? [String: Any])
        #expect(claudeDocs["type"] as? String == "stdio")
        #expect(claudeDocs["command"] as? String == fakeExe)
        #expect((claudeDocs["args"] as? [String])?.first == MCPBridge.argument)

        // 3. Muse Code
        let museJSON = try MuseTools.servers(agent: fixture.agent, cwd: fixture.root.path, launch: fixture.launch, bridgeExecutable: fakeExe)
        #expect(!museJSON.contains(Self.secretAccessToken))
        #expect(!museJSON.contains(Self.secretRefreshToken))
        let museMap = try #require(JSONSerialization.jsonObject(with: Data(museJSON.utf8)) as? [String: [String: Any]])
        let museDocs = try #require(museMap["docs"])
        #expect(museDocs["transport"] as? String == "stdio")
        #expect(museDocs["command"] as? String == fakeExe)
        #expect((museDocs["args"] as? [String])?.first == MCPBridge.argument)

        // 4. Antigravity
        let agyJSON = try AntigravityTools.servers(agent: fixture.agent, cwd: fixture.root.path, launch: fixture.launch, bridgeExecutable: fakeExe)
        #expect(!agyJSON.contains(Self.secretAccessToken))
        #expect(!agyJSON.contains(Self.secretRefreshToken))
        let agyList = try #require(JSONSerialization.jsonObject(with: Data(agyJSON.utf8)) as? [[String: Any]])
        let agyDocs = try #require(agyList.first { $0["name"] as? String == "docs" })
        #expect(agyDocs["command"] as? String == fakeExe)
        #expect((agyDocs["args"] as? [String])?.first == MCPBridge.argument)
    }

    @Test func bridgeSessionAuthenticatesListAndCallWithoutExposingToken() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        final class MockMCPProtocol: URLProtocol, @unchecked Sendable {
            nonisolated(unsafe) static var seenAuthHeaders: [String?] = []

            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

            override func startLoading() {
                let auth = request.value(forHTTPHeaderField: "Authorization")
                Self.seenAuthHeaders.append(auth)

                var body = Data()
                if let direct = request.httpBody {
                    body = direct
                } else if let stream = request.httpBodyStream {
                    stream.open()
                    var buf = [UInt8](repeating: 0, count: 4096)
                    while stream.hasBytesAvailable {
                        let n = stream.read(&buf, maxLength: buf.count)
                        if n > 0 { body.append(buf, count: n) } else { break }
                    }
                    stream.close()
                }
                let rpc = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
                let method = rpc["method"] as? String ?? ""
                let id = rpc["id"] ?? 1

                let payload: [String: Any]
                switch method {
                case "initialize":
                    payload = ["jsonrpc": "2.0", "id": id, "result": [
                        "protocolVersion": "2025-03-26",
                        "capabilities": ["tools": [:] as [String: Any]],
                        "serverInfo": ["name": "mock-docs", "version": "1.0"]
                    ] as [String: Any]]
                case "tools/list":
                    payload = ["jsonrpc": "2.0", "id": id, "result": [
                        "tools": [["name": "search_docs", "description": "Search docs", "inputSchema": [
                            "type": "object", "required": ["q", "limit"], "additionalProperties": false, "properties": [
                                "q": ["type": "string", "description": "Words", "minLength": 1],
                                "limit": ["type": "integer", "maximum": 50, "minimum": 1, "default": 10]
                            ] as [String: Any]
                        ] as [String: Any]] as [String: Any]]
                    ]]
                case "tools/call":
                    payload = ["jsonrpc": "2.0", "id": id, "result": [
                        "content": [["type": "text", "text": "found 1 doc"]]
                    ]]
                default:
                    payload = ["jsonrpc": "2.0", "id": id, "result": [:] as [String: Any]]
                }
                let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                               headerFields: ["Content-Type": "application/json", "Mcp-Session-Id": "sess-1"])!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            }

            override func stopLoading() {}
        }

        MockMCPProtocol.seenAuthHeaders = []
        let config = MCPBridge.Config(
            name: "docs",
            url: "https://docs.example.invalid/mcp",
            headers: ["X-Custom": "1"],
            piHome: fixture.piHome.path,
            space: nil,
            oauth: nil,
            oauthEnvironment: [:],
            timeout: 10
        )

        final class Collector: @unchecked Sendable {
            private let lock = NSLock()
            private var frames: [Data] = []
            func append(_ data: Data) { lock.withLock { frames.append(data) } }
            func all() -> [Data] { lock.withLock { frames } }
        }
        let collector = Collector()
        let session = MCPBridge.Session(config: config) { data in
            collector.append(data)
        }
        defer { session.close() }

        await NativeMCP.$httpProtocol.withValue(MockMCPProtocol.self) {
            let initReq = try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": [:]])
            await session.handle(line: initReq)

            let listReq = try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": [:]])
            await session.handle(line: listReq)

            let callReq = try! JSONSerialization.data(withJSONObject: [
                "jsonrpc": "2.0", "id": 3, "method": "tools/call",
                "params": ["name": "search_docs", "arguments": ["q": "oauth"]]
            ])
            await session.handle(line: callReq)
        }

        let collected = collector.all().compactMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        #expect(collected.count == 3)
        // Confirm the Bearer token reached the remote HTTPS server via NativeMCP.HTTP.
        #expect(MockMCPProtocol.seenAuthHeaders.contains("Bearer \(Self.secretAccessToken)"))
        // Confirm tools/list and tools/call succeeded and never leaked the token into stdout replies.
        let listReply = try #require(collected.first { $0["id"] as? Int == 2 }?["result"] as? [String: Any])
        let tools = try #require(listReply["tools"] as? [[String: Any]])
        #expect(tools.first?["name"] as? String == "search_docs")
        // A restarted bridge must list the same tools in the same bytes, so the order is written out here.
        let listed = collector.all().map { String(decoding: $0, as: UTF8.self) }.first { $0.contains("inputSchema") }
        #expect(listed == #"{"id":2,"jsonrpc":"2.0","result":{"tools":[{"description":"Search docs","inputSchema":{"additionalProperties":false,"#
            + #""properties":{"limit":{"default":10,"maximum":50,"minimum":1,"type":"integer"},"q":{"description":"Words","minLength":1,"type":"string"}},"#
            + #""required":["q","limit"],"type":"object"},"name":"search_docs"}]}}"#)
        let callReply = try #require(collected.first { $0["id"] as? Int == 3 }?["result"] as? [String: Any])
        let content = try #require(callReply["content"] as? [[String: Any]])
        #expect(content.first?["text"] as? String == "found 1 doc")
        let allRepliesText = String(decoding: try JSONSerialization.data(withJSONObject: collected), as: UTF8.self)
        #expect(!allRepliesText.contains(Self.secretAccessToken))
    }
}
