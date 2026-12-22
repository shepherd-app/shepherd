import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdTestKit

/// The host's answers to a Kestrel thread's credential requests for a remote MCP server: from pi's own store, read as pi's
/// auth provider reads it, with a native renewal only where pi would renew.
@Suite("Kestrel's MCP sign-ins")
struct KestrelMCPCredentialsTests {
    struct Fixture {
        let home: URL
        let signIn = KestrelMCP.SignIn(name: "linear-app", url: "https://mcp.example.com/mcp")
        let renewals = Renewals()

        init() throws { home = try makeScratchDirectory("kestrel-mcp-auth") }

        func store(_ json: String) throws {
            try Data(json.utf8).write(to: home.appendingPathComponent("mcp-auth.json"))
        }

        func ask(_ reason: String, rejected: String? = nil, challenge: String? = nil, server: String = "linear_app",
                 signIn: KestrelMCP.SignIn? = nil, renewed: KestrelMCPCredentials.Renewed = .token("at-new", expiresAt: 1_900_000_000_000),
                 now: Date = Date(timeIntervalSince1970: 1_800_000_000)) async -> [String: JSONValue] {
            var request: [String: JSONValue] = ["server": .string(server), "reason": .string(reason)]
            if let rejected { request["rejected"] = .string(rejected) }
            if let challenge { request["challenge"] = .string(challenge) }
            let renewals = self.renewals
            return await KestrelMCPCredentials.answer(.object(request), signIns: ["linear_app": signIn ?? self.signIn], piHome: home, now: now) {
                _, mode, rejected, challenge in
                renewals.add("\(mode) \(rejected ?? "-") \(challenge ?? "-")")
                return renewed
            }
        }
    }

    final class Renewals: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String] = []
        var all: [String] { lock.withLock { values } }
        func add(_ value: String) { lock.withLock { values.append(value) } }
    }

    static let needsSignIn: [String: JSONValue] = ["error": .string("needs_sign_in"),
                                                  "message": .string("MCP server \"linear-app\" requires sign-in. Run /mcp to sign in.")]
    static func given(_ token: String, expiresAt: Double? = nil) -> [String: JSONValue] {
        var fields: [String: JSONValue] = ["authorization": .string("Bearer \(token)"), "credential": .string(KestrelMCPCredentials.credential(token))]
        if let expiresAt { fields["expiresAt"] = .number(expiresAt) }
        return fields
    }

    @Test func noSignInSendsNoAuthorizationAndAStoredTokenIsGivenAsItIs() async throws {
        let fixture = try Fixture()
        #expect(await fixture.ask("start") == [:], "no store: the server is asked without, and a 401 decides")
        try fixture.store(#"{"mcp__linear_app|https://mcp.example.com/mcp": {"tokens": {"access_token": "at-1", "refresh_token": "rt-1"}, "tokensExpireAt": 1800003600000}}"#)
        #expect(await fixture.ask("start") == Self.given("at-1", expiresAt: 1_800_003_600_000))
        #expect(fixture.renewals.all.isEmpty, "a token far from its expiry isn't renewed")
        #expect(KestrelMCPCredentials.credential("at-1").count == 32 && KestrelMCPCredentials.credential("at-1") != "at-1")
    }

    @Test func aTokenAboutToExpireIsRenewedAsPiRenewsIt() async throws {
        let fixture = try Fixture()
        try fixture.store(#"{"mcp__linear_app|https://mcp.example.com/mcp": {"tokens": {"access_token": "at-1", "refresh_token": "rt-1"}, "tokensExpireAt": 1800000020000}}"#)
        #expect(await fixture.ask("expiring") == Self.given("at-new", expiresAt: 1_900_000_000_000))
        #expect(fixture.renewals.all == ["token - -"])
    }

    @Test func aRefusedTokenIsRenewedUnlessANewerOneIsStoredOrNothingCanRenewIt() async throws {
        let fixture = try Fixture()
        try fixture.store(#"{"mcp__linear_app|https://mcp.example.com/mcp": {"tokens": {"access_token": "at-1", "refresh_token": "rt-1"}}}"#)
        let refused = KestrelMCPCredentials.credential("at-1")
        let challenge = #"Bearer resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource/mcp""#
        #expect(await fixture.ask("unauthorized", rejected: refused, challenge: challenge) == Self.given("at-new", expiresAt: 1_900_000_000_000))
        #expect(fixture.renewals.all == ["refresh \(refused) \(challenge)"], "the challenge goes to pi's refresh, for its metadata")
        #expect(await fixture.ask("unauthorized", rejected: refused, renewed: .needsSignIn) == Self.needsSignIn)
        #expect(await fixture.ask("unauthorized", rejected: refused, renewed: .failed("Renewing the sign-in failed.")) ==
                ["error": .string("failed"), "message": .string("Renewing the sign-in failed.")])

        // Another thread renewed it meanwhile: the stored one is used without renewing again.
        let before = fixture.renewals.all.count
        #expect(await fixture.ask("unauthorized", rejected: KestrelMCPCredentials.credential("at-0")) == Self.given("at-1"))
        // More scope takes a new sign-in, as does a token with no refresh token.
        #expect(await fixture.ask("unauthorized", rejected: refused, challenge: #"Bearer error="insufficient_scope", scope="write""#) == Self.needsSignIn)
        try fixture.store(#"{"mcp__linear_app|https://mcp.example.com/mcp": {"tokens": {"access_token": "at-1"}}}"#)
        #expect(await fixture.ask("unauthorized", rejected: refused) == Self.needsSignIn)
        try fixture.store("{}")
        #expect(await fixture.ask("unauthorized", rejected: nil) == Self.needsSignIn)
        #expect(fixture.renewals.all.count == before)
    }

    @Test func aServerThatNeededASignInIsGivenOnlyOneMadeSince() async throws {
        let fixture = try Fixture()
        try fixture.store(#"{"mcp__linear_app|https://mcp.example.com/mcp": {"tokens": {"access_token": "at-1", "refresh_token": "rt-1"}}}"#)
        #expect(await fixture.ask("check", rejected: KestrelMCPCredentials.credential("at-1")) == Self.needsSignIn)
        try fixture.store(#"{"mcp__linear_app|https://mcp.example.com/mcp": {"tokens": {"access_token": "at-2", "refresh_token": "rt-2"}}}"#)
        #expect(await fixture.ask("check", rejected: KestrelMCPCredentials.credential("at-1")) == Self.given("at-2"))
        #expect(fixture.renewals.all.isEmpty)
    }

    @Test func aSpacesOwnServerUsesTheSpacesSignInAndSettingsServersTheSharedOne() async throws {
        let fixture = try Fixture()
        let space = KestrelMCP.SignIn(name: "linear-app", url: "https://MCP.example.com:443/mcp", space: "/work/app")
        try fixture.store("""
        {"mcp__linear_app@/work/app|https://mcp.example.com/mcp": {"tokens": {"access_token": "at-space"}},
         "mcp__linear_app|https://mcp.example.com/mcp": {"tokens": {"access_token": "at-shared"}}}
        """)
        #expect(await fixture.ask("start", signIn: space) == Self.given("at-space"), "keyed by the space, the address as pi writes it")
        try Data(#"{"mcpServers": {"linear-app": {"url": "https://mcp.example.com/mcp"}}}"#.utf8).write(to: fixture.home.appendingPathComponent("mcp.json"))
        #expect(await fixture.ask("start", signIn: space) == Self.given("at-shared"), "Settings' server is shared by every space")
    }

    @Test func aTokenGoesOnlyOverHttpsOrToThisMacAndOnlyToAServerOfTheThreads() async throws {
        let fixture = try Fixture()
        try fixture.store(#"{"mcp__linear_app|http://mcp.example.com/mcp": {"tokens": {"access_token": "at-1"}}, "mcp__linear_app|http://127.0.0.1:8123/mcp": {"tokens": {"access_token": "at-2"}}}"#)
        let plain = await fixture.ask("start", signIn: KestrelMCP.SignIn(name: "linear-app", url: "http://mcp.example.com/mcp"))
        #expect(plain["error"] == .string("failed") && plain["message"]?.stringValue?.hasPrefix("mcp.example.com uses an insecure http:// address") == true)
        #expect(await fixture.ask("start", signIn: KestrelMCP.SignIn(name: "linear-app", url: "http://127.0.0.1:8123/mcp")) == Self.given("at-2"))
        #expect(await fixture.ask("start", server: "other")["error"] == .string("failed"))
    }

    @Test func nativeRenewalRechecksTheCurrentCredentialWithoutStartingPi() async throws {
        let fixture = try Fixture()
        let renew = MCPOAuth.renewal(piHome: fixture.home)
        #expect(await renew(fixture.signIn, "token", nil, nil) == .needsSignIn)
        try fixture.store(#"{"https://mcp.example.com/mcp":{"tokens":{"access_token":"at-9"},"tokensExpireAt":4900000000000}}"#)
        #expect(await renew(fixture.signIn, "refresh", "older", nil) == .token("at-9", expiresAt: 4_900_000_000_000))
        #expect(await renew(fixture.signIn, "refresh", KestrelMCPCredentials.credential("at-9"), nil) == .needsSignIn)
        try MCPOAuth.logout(fixture.signIn, piHome: fixture.home)
        #expect(await renew(fixture.signIn, "token", nil, nil) == .needsSignIn)
        try fixture.store("not json")
        #expect(throws: MCPOAuth.Failure.storage) { try MCPOAuth.logout(fixture.signIn, piHome: fixture.home) }
        #expect(try String(contentsOf: fixture.home.appendingPathComponent("mcp-auth.json"), encoding: .utf8) == "not json")
    }

    @Test func aLateTokenCannotUndoLogoutAndAnotherServersStateIsPreserved() throws {
        let fixture = try Fixture()
        try fixture.store(#"{"https://mcp.example.com/mcp":{"tokens":{"access_token":"at"}},"other":{"extra":true}}"#)
        let store = MCPOAuth.Store(fixture.signIn, piHome: fixture.home)
        let state = try store.load()
        try store.save(state, replacing: state)
        #expect(try String(contentsOf: store.file, encoding: .utf8).contains(store.key))
        try MCPOAuth.logout(fixture.signIn, piHome: fixture.home)
        #expect(throws: MCPOAuth.Failure.changed) { try store.save(state, replacing: state) }
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: store.file)) as? [String: [String: Bool]]
        #expect(root == ["other": ["extra": true]])
    }

    @Test func endpointsAndConfiguredCallbackAreRestrictedBeforeUse() throws {
        #expect(throws: MCPOAuth.Failure.insecure(URL(string: "http://example.com")!)) {
            try MCPOAuth.HTTP.endpoint("http://example.com/private?key=secret")
        }
        for address in ["file:///etc/hosts", "https://user:secret@example.com", "javascript:alert(1)"] {
            #expect(throws: MCPOAuth.Failure.endpoint) { try MCPOAuth.HTTP.endpoint(address) }
        }
        let signIn = KestrelMCP.SignIn(name: "fixture", url: "https://example.com",
                                      oauth: #"{"clientId":"test","clientSecret":"${SHEPHERD_MCP_SECRET_FOO}","callbackUrl":"http://example.com/callback"}"#,
                                      environment: ["SHEPHERD_MCP_SECRET_FOO": "a+b"])
        let settings = try MCPOAuth.Settings.read(signIn)
        #expect(settings.clientSecret == "a+b")
        #expect(throws: MCPOAuth.Failure.configuration) { try settings.callbackURL() }
        #expect(MCPOAuth.form(["secret": "a+b &c"]) == "secret=a%2Bb%20%26c")
    }
}
