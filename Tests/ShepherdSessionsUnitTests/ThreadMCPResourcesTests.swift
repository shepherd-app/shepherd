import Foundation
import ShepherdProtocol
import ShepherdTestKit
import Testing
@testable import ShepherdSessions

@Suite("Thread MCP resource authorization")
struct ThreadMCPResourcesTests {
    struct Connection: ThreadMCPConnection {
        func run(publish: @escaping @Sendable (ThreadMCPCatalog) -> Void) async throws {}
        func close() {}
        func request(method: String, params: Data) async throws -> Data {
            let input = try JSONDecoder().decode(JSONValue.self, from: params)
            switch method {
            case "resources/list":
                if input["cursor"] == .string("next") { return Data(#"{"resources":[{"uri":"doc://second"}]}"#.utf8) }
                return Data(#"{"resources":[{"uri":"doc://first","icons":[{}],"server":"spoof"},{"uri":"ui://app"},{"uri":"doc://app","mimeType":"text/html; profile=mcp-app"}],"nextCursor":"next"}"#.utf8)
            case "resources/templates/list":
                return Data(#"{"resourceTemplates":[{"uriTemplate":"doc://{topic}"}]}"#.utf8)
            case "resources/read":
                return Data(#"{"contents":[{"uri":"doc://first","text":"hello"},{"uri":"ui://hidden","text":"omit"},{"uri":"doc://image","mimeType":"image/png","blob":"YQ=="}]}"#.utf8)
            default: throw LoopMCP.Failure("Unexpected resource method")
            }
        }
    }
    var resources: ThreadMCPResources {
        .init(sources: [.init(name: "docs", revision: "first", exposure: "deferred", connection: Connection()),
                        .init(name: "wiki", revision: "second", exposure: "direct", connection: Connection())], requiresServer: false)
    }

    @Test func pagingAndSafeReads() async throws {
        let definitions = try #require(resources.row?["tools"]?.arrayValue)
        #expect(definitions.count == 3 && definitions.allSatisfy { $0["annotations"]?["readOnlyHint"] == .bool(true) && $0["exposure"] == .string("direct") })
        let page = try await resources.call("list_mcp_resources", arguments: ["server": .string("docs")])
        #expect(page["structuredContent"]?["nextCursor"] == .string("next"))
        let all = try await resources.call("list_mcp_resources", arguments: [:])
        let items = try #require(all["structuredContent"]?["resources"]?.arrayValue)
        #expect(items.compactMap { $0["server"]?.stringValue } == ["docs", "docs", "wiki", "wiki"])
        #expect(items.allSatisfy { $0["icons"] == nil })
        let templates = try await resources.call("list_mcp_resource_templates", arguments: [:])
        #expect(templates["structuredContent"]?["resourceTemplates"]?.arrayValue?.count == 2)
        let read = try await resources.call("read_mcp_resource", arguments: ["server": .string("docs"), "uri": .string("doc://first")])
        #expect(read["content"]?.arrayValue?.compactMap { $0["type"]?.stringValue } == ["text", "image"])
        #expect(read["structuredContent"]?["contents"]?.arrayValue?.count == 2)
    }

    @Test func unknownTargetsAndUnnamedLoopReadsAreRefused() async throws {
        let scoped = ThreadMCPResources(sources: resources.sources, requiresServer: true)
        await #expect(throws: LoopMCP.Failure.self) { try await scoped.call("list_mcp_resources", arguments: [:]) }
        await #expect(throws: LoopMCP.Failure.self) { try await resources.call("list_mcp_resources", arguments: ["server": .string("other")]) }
        await #expect(throws: LoopMCP.Failure.self) { try await resources.call("read_mcp_resource", arguments: ["server": .string("docs"), "uri": .string("ui://app")]) }
        await #expect(throws: LoopMCP.Failure.self) { try await resources.call("tools/call", arguments: [:]) }
    }

    @Test func registrationCannotReplaceFileServersOrBorrowTheirSecrets() throws {
        let root = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let home = PiHome(directory: root, engine: .missing(app: root), userHome: root.path)
        try Data(#"{"mcpServers":{"a-b":{"command":"/file"},"off":{"command":"/off","enabled":false}}}"#.utf8).write(to: home.mcpConfig)
        let secret = "SHEPHERD_MCP_SECRET_DOCS"
        let registrations: [String: Any] = ["a_b": ["command": "/override"], "off": ["command": "/override"],
            "docs": ["command": "/other", "env": ["VALUE": "${SHEPHERD_MCP_SECRET_DOCS}"]], "wiki": ["command": "/wiki"]]
        let env = [LoopScopeExtension.environmentKey: #"{"servers":["a_b","docs","off"]}"#, secret: "private"]
        let candidates = KestrelMCP.candidates(environment: env, piHome: root, cwd: root.path, userHome: root.path, registrations: registrations)
        #expect(candidates.compactMap { $0.entry["command"] as? String } == ["/file", "/off", "/other"])
        let docs = try #require(candidates.last)
        let server = try NativeMCP.server(docs, home: home, cwd: root.path, environment: env, timeout: 10)
        guard case .stdio(_, _, let child) = server.endpoint else { Issue.record("Expected local transport"); return }
        #expect(child[secret] == nil && child["VALUE"] != "private")
    }
}
