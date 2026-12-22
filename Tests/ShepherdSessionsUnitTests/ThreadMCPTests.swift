import Foundation
import Testing
import ShepherdProtocol
import ShepherdTestKit
@testable import ShepherdSessions

@Suite("Shared MCP thread policy")
struct ThreadMCPTests {
    @Test func exposesOnlySelectedToolsWithAnnotationsAndSchemas() throws {
        let data = Data(#"[{"name":"hidden"},{"name":"read-files","inputSchema":{"type":"object"},"annotations":{"readOnlyHint":true}},{"name":"write"}]"#.utf8)
        let tools = try ThreadMCP.definitions(data, namespace: "mcp__docs", exposure: "hidden", overrides: ["read-files": "deferred", "write": "direct"])
        #expect(tools.compactMap { $0["name"]?.stringValue } == ["mcp__docs__read_files", "mcp__docs__write"])
        #expect(tools.first?["annotations"]?["readOnlyHint"] == .bool(true))
        #expect(tools.first?["inputSchema"]?["type"] == .string("object"))
        #expect(tools.first?["exposure"] == .string("deferred"))
    }

    @Test func oneSpaceClaimsAnUnscopedSignInBeforeFirstRefresh() throws {
        let home = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent("mcp-auth.json")
        try Data(#"{"mcp__docs|https://docs.invalid/":{"tokens":{"access_token":"example"}}}"#.utf8).write(to: file)
        var signIn = KestrelMCP.SignIn(name: "docs", url: "https://docs.invalid", space: "/first")
        #expect(KestrelMCPCredentials.Stored.read(signIn, piHome: home)?.token == "example")
        signIn.space = "/second"
        #expect(KestrelMCPCredentials.Stored.read(signIn, piHome: home)?.token == nil)
    }

    @Test(arguments: ["Authorization", "Proxy-Authorization", "Cookie", "X-key", "clientSecret", "X-AUTH", "token"])
    func neverTransmitCredentialsOverPlainHTTP(_ header: String) {
        let refusal = KestrelMCPCredentials.insecureHeader("http://host.invalid/path", names: [header])
        #expect(refusal?.contains("remove its \(header) header") == true)
        for allowed in ["https://host.invalid", "http://127.0.2.3", "http://localhost", "http://[::1]"] {
            #expect(KestrelMCPCredentials.insecureHeader(allowed, names: [header]) == nil)
        }
        #expect(KestrelMCPCredentials.insecureHeader("http://host.invalid", names: ["X-Region"]) == nil)
        #expect(KestrelMCPCredentials.insecure("http://127.999.999.999") != nil)
    }
}
