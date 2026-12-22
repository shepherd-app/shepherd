import Foundation
import Testing
@testable import ShepherdSessions
import ShepherdTestSupport

/// Intercept the host's actual URLRequests, not the stock SDK's fetch. Only this suite installs
/// the protocol on its task's sessions; serialize the examples sharing its recording.
@Suite("MCP transport and OAuth trust", .serialized, .integrationTimeLimit)
struct MCPTransportSecurityTests {
    private static let plain = "http://mcp.example.test/mcp"
    private static let allowed = ["https://mcp.example.test/mcp", "http://localhost:8123/mcp",
                                  "http://127.8.9.10:8123/mcp", "http://[::1]:8123/mcp"]
    private static let reason = "mcp.example.test uses an insecure http:// address. Sign-in needs https://."
    private static let fix = reason + " Change the server's address to https://, or "
    private let call = LoopMCP.Request(server: "acme", tool: "echo", arguments: Data("{}".utf8))

    private func fixture(_ url: String, saved: Bool = false, headers: [String: String] = [:]) throws -> PiHome {
        let dir = try makeScratchDirectory("mcp-security")
        let home = PiHome(directory: dir, engine: .missing(app: dir), userHome: dir.path)
        let entry: [String: Any] = ["url": url, "headers": headers]
        try JSONSerialization.data(withJSONObject: ["mcpServers": ["acme": entry]]).write(to: home.mcpConfig)
        if saved {
            let store = MCPOAuth.Store(.init(name: "acme", url: url), piHome: dir)
            try store.save(["tokens": ["access_token": "saved-token", "token_type": "Bearer"]])
        }
        return home
    }

    private func echo(_ home: PiHome) async throws -> Data {
        let context = LoopMCP.Context(directory: home.directory.path, space: "", environment: ["SHEPHERD_TEST_MCP_SECRET": "from-environment"])
        return try await NativeMCP.call(call, context: context, home: home)
    }

    @Test func plainHTTPRefusesSavedAndProviderTokensBeforeSendingAnything() async throws {
        try await NativeMCP.$httpProtocol.withValue(StandIn.self) {
            StandIn.recording.reset()
            let home = try fixture(Self.plain, saved: true)
            let report = try await NativeMCP.list(home: home, environment: [:], timeout: 5)
            let json = try JSONSerialization.jsonObject(with: Data(report.utf8)) as? [String: Any]
            let row = try #require((json?["servers"] as? [[String: Any]])?.first)
            #expect(row["state"] as? String == "failed")
            let refusal = Self.fix + "sign out of it."
            #expect(row["error"] as? String == refusal)
            await #expect { try await echo(home) } throws: { ($0 as? LoopMCP.Failure)?.description == refusal }
            let provider = try fixture(Self.plain)
            await #expect {
                try await NativeMCP.http(URL(string: Self.plain)!, headers: [:], signIn: nil, home: provider, call: call, timeout: 5) {
                    Issue.record("Provider token lookup should be refused before accessing credentials")
                    return "provider-token"
                }
            } throws: { ($0 as? LoopMCP.Failure)?.description == refusal }
            #expect(StandIn.recording.requests.isEmpty)
        }
    }

    @Test(arguments: ["Authorization", "X-API-Key", "Api-Key", "Proxy-Authorization", "Cookie", "x-auth-token", "X-Client-Secret"])
    func credentialHeadersNeverGoToPlainHTTP(_ name: String) async throws {
        try await NativeMCP.$httpProtocol.withValue(StandIn.self) {
            StandIn.recording.reset()
            let value = name == "Authorization" ? "Bearer hand-written" : "${SHEPHERD_TEST_MCP_SECRET}"
            let home = try fixture(Self.plain, headers: [name: value])
            await #expect { try await echo(home) } throws: {
                ($0 as? LoopMCP.Failure)?.description == Self.fix + "remove its \(name) header."
            }
            #expect(StandIn.recording.requests.isEmpty)
        }
    }

    @Test(arguments: allowed + [plain], [true, false])
    func permittedRequestsReachTheConfiguredServer(_ url: String, useHeaders: Bool) async throws {
        try await NativeMCP.$httpProtocol.withValue(StandIn.self) {
            StandIn.recording.reset()
            let secure = url != Self.plain
            let headers = !useHeaders ? [:] : secure ? ["Authorization": "Bearer hand-written", "X-API-Key": "key-123"] : ["X-Request-Source": "shepherd"]
            let home = try fixture(url, saved: secure && !useHeaders, headers: headers)
            let result = try await echo(home)
            let content = try JSONDecoder().decode([String: [[String: String]]].self, from: result)
            #expect(content == ["content": [["type": "text", "text": "echoed"]]])
            let requests = StandIn.recording.requests
            #expect(requests.count == 3)
            for request in requests {
                #expect(request.url?.absoluteString == url)
                let authorization = secure ? (useHeaders ? "Bearer hand-written" : "Bearer saved-token") : nil
                #expect(request.value(forHTTPHeaderField: "Authorization") == authorization)
                for (name, value) in headers { #expect(request.value(forHTTPHeaderField: name) == value) }
            }
        }
    }

    @Test(arguments: ["server", "token_endpoint", "authorization_endpoint", "registration_endpoint"])
    func rejectsPlainHTTPBeforeRegistrationOrBrowser(_ field: String) async throws {
        try await NativeMCP.$httpProtocol.withValue(StandIn.self) {
            StandIn.recording.reset(insecureField: field)
            let url = field == "server" ? Self.plain : Self.allowed[0]
            let home = try fixture(url)
            let expected = field == "server" ? Self.reason : "auth.example.test uses an insecure http:// address. Sign-in needs https://."
            await #expect {
                try await MCPOAuth.login(.init(name: "acme", url: url), piHome: home.directory, timeout: 5) { _ in
                    Issue.record("Opened an insecure sign-in")
                }
            } throws: { $0.localizedDescription == expected }
            let requests = StandIn.recording.requests
            #expect(requests.count == (field == "server" ? 0 : 2))
            for request in requests {
                #expect(request.httpMethod == "GET" && request.url?.host == "mcp.example.test")
                #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            }
        }
    }

    @Test(arguments: allowed)
    func httpsAndLoopbackProceedToRegistrationAndTheBrowser(_ url: String) async throws {
        try await NativeMCP.$httpProtocol.withValue(StandIn.self) {
            StandIn.recording.reset()
            let home = try fixture(url)
            let callback = MCPOAuth.Callback()
            let origin = String(url.dropLast(4))
            await #expect(throws: MCPOAuth.Failure.denied) {
                try await MCPOAuth.login(.init(name: "acme", url: url), piHome: home.directory, timeout: 5, callback: callback) { page in
                    #expect(page.absoluteString.hasPrefix(origin + "/auth/authorize?"))
                    let items = URLComponents(url: page, resolvingAgainstBaseURL: false)?.queryItems ?? []
                    let redirect = items.first { $0.name == "redirect_uri" }?.value ?? ""
                    let state = items.first { $0.name == "state" }?.value ?? ""
                    callback.submit(redirect + "?error=access_denied&state=" + state)
                }
            }
            #expect(StandIn.recording.requests.map { $0.url!.absoluteString } == [origin + "/.well-known/oauth-protected-resource/mcp",
                origin + "/.well-known/oauth-authorization-server/auth", origin + "/auth/register"])
        }
    }
}

private final class StandIn: URLProtocol, @unchecked Sendable {
    static let recording = Recording()
    final class Recording: @unchecked Sendable {
        private let lock = NSLock()
        private var captured = [URLRequest]()
        private var field: String?
        var requests: [URLRequest] { lock.withLock { captured } }
        func reset(insecureField: String? = nil) { lock.withLock { captured = []; field = insecureField } }
        func record(_ request: URLRequest) -> (Int, String?) {
            lock.withLock { captured.append(request); return (captured.count, field) }
        }
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let (index, field) = Self.recording.record(request)
        let url = request.url!
        let origin = String(url.absoluteString.dropLast(url.path.count))
        let auth = origin + "/auth"
        var body: [String: Any]
        switch url.path {
        case "/.well-known/oauth-protected-resource/mcp": body = ["resource": origin + "/mcp", "authorization_servers": [auth]]
        case "/.well-known/oauth-authorization-server/auth":
            body = ["issuer": auth, "authorization_endpoint": auth + "/authorize", "token_endpoint": auth + "/token", "registration_endpoint": auth + "/register"]
            if let field { body[field] = "http://auth.example.test/" + field }
        case "/auth/register": body = ["client_id": "client-1"]
        case "/mcp" where index == 1: body = ["jsonrpc": "2.0", "id": 1, "result": ["protocolVersion": "2025-06-18"]]
        case "/mcp" where index == 2: body = [:]
        case "/mcp" where index == 3: body = ["jsonrpc": "2.0", "id": 2, "result": ["content": [["type": "text", "text": "echoed"]]]]
        default: client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: body))
        client?.urlProtocolDidFinishLoading(self)
    }
}
