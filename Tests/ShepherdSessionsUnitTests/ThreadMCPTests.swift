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

    @Test func failedServersRetryOnACappedScheduleAndSomeNeverDo() {
        func delay(_ failures: Int, local: Bool = false, error: Error = NativeMCP.timedOut) -> Duration? {
            ThreadMCP.retryDelay(after: error, failures: failures, local: local)
        }
        #expect((1...6).map { delay($0) } == [1, 5, 30, 60, 60, 60].map { Duration.seconds($0) })
        #expect((1...3).map { delay($0, local: true) } == [.seconds(1), .seconds(5), nil])
        #expect(delay(1, error: NativeMCP.needsSignIn) == nil)
        #expect(delay(1, error: URLError(.notConnectedToInternet)) == .seconds(1))
    }

    @Test func repeatedSignInRestartsBackOffToOnceAMinute() {
        #expect((0...5).map { ThreadMCP.signInRestartDelay($0) } == [0, 1, 5, 30, 60, 60].map { Duration.seconds($0) })
    }

    @Test func everyDeclaredSchemaIsAnObjectWithProperties() throws {
        let data = Data(#"[{"name":"bare"},{"name":"typed","inputSchema":{"type":"object"}},{"name":"untyped","inputSchema":{"properties":{"id":{"type":"string"}}}}]"#.utf8)
        let tools = try ThreadMCP.definitions(data, namespace: "mcp__docs", exposure: "direct", overrides: [:])
        #expect(tools.map { $0["inputSchema"]?["type"] } == Array(repeating: .string("object"), count: 3))
        #expect(tools.prefix(2).map { $0["inputSchema"]?["properties"] } == Array(repeating: .object([:]), count: 2))
        #expect(tools.last?["inputSchema"]?["properties"]?["id"] != nil)
    }

    @Test(arguments: ["direct", "deferred"])
    func aNestedPropertyNameAProviderRejectsKeepsTheToolInCodemode(_ exposure: String) throws {
        let data = Data(#"[{"name":"nested","inputSchema":{"properties":{"filter":{"items":{"properties":{"$where":{}}}}}}},{"name":"long","inputSchema":{"properties":{"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa":{}}}},{"name":"data","inputSchema":{"properties":{"default":{"default":{"properties":{"$where":1}},"examples":[{"properties":{"a b":1}}]}}}}]"#.utf8)
        let tools = try ThreadMCP.definitions(data, namespace: "mcp__docs", exposure: exposure, overrides: [:])
        #expect(tools.map { $0["exposure"]?.stringValue } == ["codemode", "codemode", exposure])
    }

    @Test func longAndTakenNamesEndInAHashAndStillMatchWriteRules() throws {
        let long = String(repeating: "x", count: 80)
        let data = Data(#"[{"name":"\#(long)"},{"name":"a-b"},{"name":"a_b","annotations":{"readOnlyHint":true,"shepherdFullName":"spoofed"}},{"name":"a_b"}]"#.utf8)
        let tools = try ThreadMCP.definitions(data, namespace: "mcp__docs", exposure: "direct", overrides: [:])
        let names = tools.compactMap { $0["name"]?.stringValue }
        #expect(tools.compactMap { $0["original"]?.stringValue } == [long, "a-b", "a_b"])
        #expect(names.first?.count == 64)
        #expect(names.first?.hasPrefix(String(("mcp__docs__" + long).prefix(55)) + "_") == true)
        #expect(names[1] == "mcp__docs__a_b")
        #expect(names.last?.hasPrefix("mcp__docs__a_b_") == true)
        #expect(names.last?.count == "mcp__docs__a_b_".count + 8)
        #expect(tools.first?["annotations"]?["shepherdFullName"] == .string("mcp__docs__" + long))
        #expect(tools[1]["annotations"] == nil)
        #expect(tools.last?["annotations"]?["shepherdFullName"] == .string("mcp__docs__a_b"))
        #expect(ThreadMCP.writes(tools[0], patterns: ["mcp__docs__" + long]))
        #expect(ThreadMCP.writes(tools[2], patterns: ["mcp__docs__a_b"]))
        #expect(!ThreadMCP.writes(tools[2], patterns: []))
    }

    @Test func aRefusedCallSaysWhyOnOneBoundedLine() throws {
        func refusal(_ error: String) throws -> String? {
            var exchange = NativeMCP.Exchange()
            do {
                _ = try exchange.receive(Data(#"{"jsonrpc":"2.0","id":1,"error":\#(error)}"#.utf8))
                return nil
            } catch let failure as LoopMCP.Failure {
                #expect(!failure.permanent)
                return failure.description
            }
        }
        #expect(try refusal(#"{"code":-32602,"message":" project is required\nsee the docs "}"#)
            == "The MCP server refused: project is required see the docs")
        #expect(try refusal(#"{"message":"\#(String(repeating: "a", count: 900))"}"#)
            == "The MCP server refused: " + String(repeating: "a", count: 500))
        #expect(try refusal(#"{"code":-32603}"#) == "The MCP server rejected the request.")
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
