import Foundation
import Testing
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdTestSupport

/// Exercise the host's project action, not the upstream SDK extension. The caller returns the
/// redirect over the same action channel as a device and never visits the host's callback URL.
@Suite("Project MCP host sign-in isolation", .integrationTimeLimit)
struct ProjectMCPSignInTests {
    @Test(arguments: [".mcp.json", ".shepherd/mcp.json"])
    func projectSignInAndLogoutAreScopedAndLeaveGlobalConfigurationUntouched(_ file: String) async throws {
        let fixture = try OAuthStandIn()
        defer { fixture.stop() }
        let home = try makeScratchDirectory("project-sign-in")
        let pi = PiSetup(engine: .missing(app: home), home: home, userHome: home.path)
        let service = ProjectMCPService(pi: pi, timeout: 10)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let config = home.appendingPathComponent("mcp.json")
        let original = Data(#"{"mcpServers":{"untouched":{"command":"never-run"}}}"#.utf8)
        try original.write(to: config)
        let url = "http://127.0.0.1:\(fixture.port)/mcp"
        let web = "/spaces/acme-web", api = "/spaces/acme-api"
        func entries() throws -> [String: [String: Any]] {
            let data = try Data(contentsOf: home.appendingPathComponent("mcp-auth.json"))
            return try #require(try JSONSerialization.jsonObject(with: data) as? [String: [String: Any]])
        }
        func stored(_ key: String) throws -> String? {
            (try entries()[key + "|" + url]?["tokens"] as? [String: Any])?["access_token"] as? String
        }
        func run(_ space: String, server: String = "issues", logout: Bool = false, wrongState: Bool = false,
                 address: String? = nil, oauth: [String: Any] = [:], expectBrowser: Bool = true) async throws -> ProjectMCPResult {
            let entry: [String: Any] = ["url": address ?? url, "oauth": oauth]
            let data = try JSONSerialization.data(withJSONObject: ["mcpServers": [server: entry]])
            let text = String(decoding: data, as: UTF8.self)
            func action(_ action: ProjectMCPAction) async throws -> ProjectMCPResult {
                let result = try await service.request(directory: home.path, file: file, text: text, action: action, owner: nil, space: space)
                let reply = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
                #expect(!reply.contains("access_token") && !reply.contains("code-"))
                return result
            }
            let id = try #require(try await action(logout ? .logout(server: server) : .login(server: server)).id)
            try await eventually("project action reaches browser or finishes") {
                let result = try await action(.poll(id: id))
                return result.phase != .waiting || result.authorizationURL != nil
            }
            let result = try await action(.poll(id: id))
            if !expectBrowser || logout {
                #expect(result.authorizationURL == nil)
                return result
            }
            let page = try #require(result.authorizationURL.flatMap(URL.init(string:)))
            try #require(page.host == "127.0.0.1" && page.port == fixture.port)
            let (_, response) = try await session.data(from: page, delegate: MCPOAuth.HTTP())
            let location = try #require((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location"))
            var redirect = try #require(URLComponents(string: location))
            if wrongState {
                redirect.queryItems = redirect.queryItems?.map { $0.name == "state" ? URLQueryItem(name: "state", value: "wrong") : $0 }
            }
            _ = try await action(.complete(id: id, redirectURL: try #require(redirect.string)))
            try await eventually("project token exchange") { try await action(.poll(id: id)).phase != .waiting }
            return try await action(.poll(id: id))
        }
        let insecure = try await run(web, address: "http://mcp.example.invalid/mcp", expectBrowser: false)
        #expect(insecure.phase == .failed)
        #expect(insecure.message == "mcp.example.invalid uses an insecure http:// address. Sign-in needs https://.")
        #expect(try await run(web).phase == .done)
        let first = try #require(try stored("mcp__issues@" + web))
        #expect(try entries()["mcp__issues|" + url] == nil)
        #expect(try Data(contentsOf: config) == original)
        #expect(try await run(api).phase == .done)
        let second = try #require(try stored("mcp__issues@" + api))
        #expect(first != second)
        #expect(try stored("mcp__issues@" + web) == first)
        #expect(try await run(web, server: "untouched").phase == .done)
        #expect(try stored("mcp__untouched") != nil)
        #expect(try await run(web, logout: true).phase == .done)
        #expect(try entries()["mcp__issues@" + web + "|" + url] == nil)
        #expect(try stored("mcp__issues@" + api) == second)
        #expect(try await run(web, wrongState: true).phase == .failed)
        if file == ".shepherd/mcp.json" {
            let invalid: [[String: Any]] = [["callbackUrl": "http://0.0.0.0:18080/callback"], ["callbackPort": 99999],
                ["authServerMetadataUrl": "http://example.invalid/metadata"], ["clientSecret": "!touch should-never-run"]]
            for oauth in invalid {
                do { #expect(try await run(web, oauth: oauth, expectBrowser: false).phase == .failed) }
                catch let error as ProjectFileError { #expect(error.code == "invalid") }
            }
        }
        #expect(try stored("mcp__issues@" + web) == nil)
        #expect(try stored("mcp__issues@" + api) == second)
        #expect(try Data(contentsOf: config) == original)
        await service.cancelAll()
    }
}
