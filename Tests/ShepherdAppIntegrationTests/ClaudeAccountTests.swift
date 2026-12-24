import Foundation
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport
import Testing
@testable import ShepherdApp

@Suite("Claude Code host accounts", .mainActorExclusive)
@MainActor
struct ClaudeAccountTests {
    private struct Keys: ClaudeAPIKeyStore {
        let memory = InMemorySecretStore()
        func read() -> String? { memory.value(for: "key") }
        func write(_ key: String?) throws {
            if let key { try memory.set(key, for: "key") } else { memory.remove("key") }
        }
    }

    private static let fixture = #"""
    #!/bin/sh
    set -eu
    test "$1" = auth
    test "$PWD" -ef "$HOME"
    test "$CLAUDE_CONFIG_DIR" = "$HOME/config"
    if test "$2" != login; then test "$BROWSER" = /usr/bin/true; fi
    test "$DISABLE_UPDATES" = 1
    test -z "${ANTHROPIC_API_KEY-}${CLAUDE_CODE_OAUTH_TOKEN-}${ANTHROPIC_BASE_URL-}"
    case "$2" in
        login)
            echo 'private-diagnostic https://claude.ai.example.invalid/oauth/authorize?bad=1' >&2
            echo 'Open https://claude.ai/oauth/authorize?state=fixture' >&2
            if test -f "$HOME/approved-in-browser"; then
                "$BROWSER" 'https://claude.com/cai/oauth/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A43321%2Fcallback'
            else
                printf '%s' 'https://claude.com/cai/oauth/authorize?' > "${BROWSER%/*}/link"
                printf '%s\n' 'redirect_uri=http%3A%2F%2Flocalhost%3A43321%2Fcallback' > "${BROWSER%/*}/link"
            fi
            # Fill more than a pipe buffer before accepting stdin. The host has to
            # keep draining diagnostics while it forwards the client's code.
            /usr/bin/yes private-diagnostic | /usr/bin/head -n 12000 >&2
            if test -f "$HOME/approved-in-browser"; then
                touch "$CLAUDE_CONFIG_DIR/session"
                exit 0
            fi
            read -r answer
            if test "$answer" = denied; then printf 'Keychain denied private-diagnostic' >&2; exit 1; fi
            test "$answer" = fixture-code
            touch "$CLAUDE_CONFIG_DIR/session"
            ;;
        status)
            if test -f "$CLAUDE_CONFIG_DIR/session"; then
                echo '{"loggedIn":true,"authMethod":"claude.ai","unrelated":"private-diagnostic"}'
            else
                echo '{"loggedIn":false,"authMethod":"none"}'
                exit 1
            fi
            ;;
        logout) rm "$CLAUDE_CONFIG_DIR/session" ;;
        *) exit 2 ;;
    esac
    """#

    private nonisolated static func waitForLink(_ id: UUID, client: RemoteHostClient) async throws {
        try await eventually("Claude browser challenge") {
            guard case .signIn(let progress) = try await client.hostConfig(.signIn(id: id, action: .poll)) else { return false }
            return progress.authorizationURL == "https://claude.ai/oauth/authorize?state=fixture" && progress.wantsCode
                && progress.prompt?.kind == .manualCode && progress.localAuthorizationURL?.contains("localhost%3A43321") == true
        }
    }

    @Test func subscriptionAndKeyAreIndependentOnTheHost() async throws {
        let host = try ScratchServer()
        defer { host.stop() }
        let executable = host.dir.appendingPathComponent("fixture-claude")
        try Self.fixture.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let account = ClaudeAccount(executable: executable, root: host.dir.appendingPathComponent("ClaudeCode"), keys: Keys(),
                                    temporary: host.dir.appendingPathComponent("claude-tmp"))
        let store = ClaudeAccountStore(resolve: { account }, validate: { key in
            guard key == "fixture-good" else { throw RemoteCreateAgentError("fixture-invalid") }
        })
        let pi = host.server.pi
        HostStores(mcp: MCPStore(dependencies: .app(pi: pi, openURL: { _ in }, copy: { _ in })),
                   subagents: { SubagentDefinitionsModel(pi: pi) }, piAuth: PiAuthStore(pi: pi), yourPi: YourPiModel(pi: pi),
                   remoteSignIns: RemoteSignIns(), claude: store).serve(on: host.server)
        let socket = host.dir.appendingPathComponent("h.sock").path
        let tokenURL = host.dir.appendingPathComponent("remote-token")
        try host.server.startLocalListener(path: socket, tokenURL: tokenURL)
        let token = try String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let client = RemoteHostClient(localSocket: socket)
        _ = try await client.connect(host: "", port: 0, token: token, clientName: "Shepherd")
        defer { client.disconnect() }
        func change(_ provider: String, _ action: HarnessAccountAction) async throws -> RemoteHostConfigResult {
            try await client.hostConfig(.harnessAccount(harness: "claude", provider: provider, action: action))
        }
        func begin() async throws -> UUID {
            guard case .signIn(let progress) = try await change("subscription", .signIn) else {
                throw RemoteCreateAgentError("Missing Claude sign-in")
            }
            try await Self.waitForLink(progress.id, client: client)
            return progress.id
        }
        let first = try await begin()
        _ = try await client.hostConfig(.signIn(id: first, action: .cancel))
        try await eventuallyOnMain("Cancelled Claude login released") { !store.pending }
        let saved = try await change("api-key", .saveKey("fixture-good"))
        #expect(!String(decoding: try JSONEncoder().encode(saved), as: UTF8.self).contains("fixture-good"))
        do {
            _ = try await change("api-key", .saveKey("fixture-invalid"))
            Issue.record("Invalid key accepted")
        } catch RemoteHostClientError.rejected(_, let message) { #expect(!message.contains("fixture-invalid")) }
        #expect(try account.environment()["ANTHROPIC_API_KEY"] == "fixture-good")
        let denied = try await begin()
        _ = try await client.hostConfig(.signIn(id: denied, action: .complete("denied")))
        try await eventuallyOnMain("Denied Keychain request settled") { !store.pending }
        guard case .signIn(let failure) = try await client.hostConfig(.signIn(id: denied, action: .poll)) else {
            Issue.record("Expected Claude failure"); return
        }
        #expect(failure.phase == .failed && failure.message?.contains("Keychain") == true)
        #expect(failure.message?.contains("private-diagnostic") == false && failure.localAuthorizationURL == nil)
        let id = try await begin()
        guard case .signIn(let challenge) = try await client.hostConfig(.signIn(id: id, action: .poll)) else {
            Issue.record("Expected sign-in code prompt"); return
        }
        let promptID = try #require(challenge.prompt?.id)
        _ = try await client.hostConfig(.signIn(id: id, action: .complete("  fixture-code\n", promptID: promptID)))
        try await eventuallyOnMain("Claude login finished") { !store.pending }
        guard case .signIn(let done) = try await client.hostConfig(.signIn(id: id, action: .poll)),
              case .providers(let rows) = try await client.hostInventory(.harnessAccounts(harness: "claude")) else {
            Issue.record("Missing Claude account inventory"); return
        }
        #expect(done.phase == .done && done.authorizationURL == nil)
        #expect(rows.map(\.auth) == [.signedIn, .apiKey])
        #expect(!String(decoding: try JSONEncoder().encode(rows), as: UTF8.self).contains("private-diagnostic"))
        _ = try await change("api-key", .signOut)
        #expect(try account.environment()["ANTHROPIC_API_KEY"] == nil)
        #expect(await Task.detached { account.isSignedIn() }.value)
        _ = try await change("subscription", .signOut)
        #expect(await Task.detached { !account.isSignedIn() }.value)

        // The CLI's local callback can finish without a code or a client .complete request.
        try Data().write(to: host.dir.appendingPathComponent("ClaudeCode/approved-in-browser"))
        guard case .signIn(let automatic) = try await change("subscription", .signIn) else {
            Issue.record("Expected automatic browser approval"); return
        }
        try await eventuallyOnMain("Browser callback finished without manual input") { !store.pending }
        guard case .signIn(let approved) = try await client.hostConfig(.signIn(id: automatic.id, action: .poll)) else {
            Issue.record("Missing browser approval"); return
        }
        #expect(approved.phase == .done && approved.prompt == nil)
        #expect(approved.authorizationURL == nil && approved.localAuthorizationURL == nil)
    }
}
