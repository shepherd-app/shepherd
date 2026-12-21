import Foundation
import Testing
@testable import ShepherdSessions
import ShepherdTestSupport

@Suite("MCP sign-in without an engine", .integrationTimeLimit)
struct MCPOAuthIntegrationTests {
    @Test(arguments: [false, true])
    func aLoopbackOrRemoteBrowserCompletesPKCEAndRefreshRotatesOnlyOnce(remote: Bool) async throws {
        let oauth = try OAuthStandIn()
        defer { oauth.stop() }
        let home = try makeScratchDirectory("native-mcp")
        let signIn = KestrelMCP.SignIn(name: "issues-app", url: "http://127.0.0.1:\(oauth.port)/mcp",
                                      oauth: #"{"clientName":"Shepherd","scope":"read issues:write"}"#, space: "/work")
        let callback = MCPOAuth.Callback()
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let urls = AsyncStream<URL>.makeStream()
        let login = Task {
            defer { urls.continuation.finish() }
            try await MCPOAuth.login(signIn, piHome: home, timeout: 10, callback: callback) { urls.continuation.yield($0) }
        }
        defer { login.cancel() }
        for await url in urls.stream {
            let (_, response) = try await session.data(from: url, delegate: remote ? MCPOAuth.HTTP() : nil)
            if remote {
                callback.submit(try #require((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location")))
            } else {
                #expect((response as? HTTPURLResponse)?.statusCode == 200)
            }
        }
        try await login.value
        let store = MCPOAuth.Store(signIn, piHome: home)
        #expect(store.key == "mcp__issues_app@/work|\(signIn.url)")
        let attributes = try FileManager.default.attributesOfItem(atPath: store.file.path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        let state = try store.load()
        #expect(state["oauthState"] == nil && state["codeVerifier"] == nil)
        #expect((state["clientInformation"] as? [String: Any])?["client_id"] as? String == "client-1")
        #expect((state["tokens"] as? [String: Any])?["scope"] as? String == "read issues:write")
        let old = try #require(KestrelMCPCredentials.Stored.read(signIn, piHome: home)?.token)
        let refused = KestrelMCPCredentials.credential(old)
        let renew = MCPOAuth.renewal(piHome: home)
        async let one = renew(signIn, "refresh", refused, nil)
        async let two = renew(signIn, "refresh", refused, nil)
        let results = await [one, two]
        #expect(results[0] == results[1])
        let current = try #require(KestrelMCPCredentials.Stored.read(signIn, piHome: home))
        let new = try #require(current.token)
        #expect(current.refreshable && old != new && current.expiresAt != nil)
        #expect(results[0] == .token(new, expiresAt: current.expiresAt))
        let log = try oauth.log()
        #expect(log.filter { ($0["body"] as? String)?.contains("grant_type=refresh_token") == true }.count == 1)
        try oauth.post("/test/revoke")
        #expect(await renew(signIn, "refresh", KestrelMCPCredentials.credential(new), nil) == .needsSignIn)
        #expect(try store.load()["tokens"] == nil)
        try MCPOAuth.logout(signIn, piHome: home)
        #expect(try store.load().isEmpty)
    }

    @Test func anExpiredLegacyEntryRenewsWithTheConfiguredClientAndKeepsItsSecretOutOfStorage() async throws {
        let oauth = try OAuthStandIn()
        defer { oauth.stop() }
        try oauth.post("/test/grant", "at-old rt-seed read")
        let home = try makeScratchDirectory("native-mcp-client")
        let signIn = KestrelMCP.SignIn(name: "issues", url: "http://127.0.0.1:\(oauth.port)/mcp",
                                      oauth: #"{"clientId":"configured","clientSecret":"${SHEPHERD_MCP_SECRET_TEST}"}"#,
                                      environment: ["SHEPHERD_MCP_SECRET_TEST": "client+secret"])
        let store = MCPOAuth.Store(signIn, piHome: home)
        let legacy = [signIn.url: ["tokens": ["access_token": "at-old", "refresh_token": "rt-seed"], "tokensExpireAt": 1] as [String: Any]]
        try JSONSerialization.data(withJSONObject: legacy).write(to: store.file)
        let result = await MCPOAuth.renewal(piHome: home)(signIn, "token", nil, nil)
        guard case .token(let access, _) = result else { Issue.record("No renewed token"); return }
        #expect(access != "at-old")
        let basic = Data("configured:client+secret".utf8).base64EncodedString()
        let exchange = try #require(oauth.log().last { $0["path"] as? String == "/auth/token" })
        #expect(exchange["authorization"] as? String == "Basic " + basic)
        let json = try String(contentsOf: store.file, encoding: .utf8)
        #expect(json.contains(store.key) && !json.contains("client+secret") && !json.contains(basic))
    }

    @Test func wrongStateAndCancellationNeverSaveTokens() async throws {
        let oauth = try OAuthStandIn()
        defer { oauth.stop() }
        let home = try makeScratchDirectory("native-mcp-rejected")
        let signIn = KestrelMCP.SignIn(name: "issues", url: "http://127.0.0.1:\(oauth.port)/mcp")
        let callback = MCPOAuth.Callback()
        await #expect(throws: MCPOAuth.Failure.redirect) {
            try await MCPOAuth.login(signIn, piHome: home, timeout: 5, callback: callback) { url in
                let redirect = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "redirect_uri" }?.value ?? ""
                callback.submit(redirect + "?state=wrong&code=oops")
            }
        }
        let started = AsyncStream<Void>.makeStream()
        let task = Task {
            defer { started.continuation.finish() }
            try await MCPOAuth.login(signIn, piHome: home, timeout: 5) { _ in started.continuation.yield(()) }
        }
        for await _ in started.stream { task.cancel(); break }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!FileManager.default.fileExists(atPath: MCPOAuth.Store(signIn, piHome: home).file.path))
        #expect(try !oauth.log().contains { $0["path"] as? String == "/auth/token" })
    }
}
