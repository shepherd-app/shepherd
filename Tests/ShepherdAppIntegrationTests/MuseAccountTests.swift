import Foundation
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport
import Testing
@testable import ShepherdApp

@Suite("Muse Code accounts on the host", .mainActorExclusive)
@MainActor
struct MuseAccountTests {
    // Only a scratch executable and memory-backed credentials. Never invoke Muse or the Keychain.
    private func fixture(_ home: URL) throws -> MuseAccounts {
        let helper = home.appendingPathComponent("muse-fixture")
        let script = #"""
        #!/bin/sh
        set -eu
        test "$1" = serve && test -z "${META_API_KEY+x}" && test "$MUSE_HOME" -ef "$PWD" || exit 1
        read -r request
        case "$request" in *'"experimentalApi":true'*) ;; *) exit 2 ;; esac
        if test -f unsupported; then
            echo '{"jsonrpc":"2.0","id":1,"result":{"experimentalApi":false}}'
            read -r request && touch unexpected
            exit 3
        fi
        echo '{"jsonrpc":"2.0","id":1,"result":{"experimentalApi":true}}'
        read -r notification
        case "$notification" in *'"initialized"'*) ;; *) exit 4 ;; esac
        read -r request
        case "$request" in *'"account/read"'*) ;; *) exit 5 ;; esac
        state=loggedOut
        if test -f signed-in; then state=accountLogin; fi
        if test -f shared-key; then state=apiKey; fi
        echo '{"jsonrpc":"2.0","id":2,"result":{"credentialRequired":true,"state":"'"$state"'"}}'
        read -r request
        case "$request" in
          *'"account/loginStart"'*'"deviceCode"'*)
            echo '{"jsonrpc":"2.0","id":3,"result":{"verificationUrl":"https://dev.meta.ai/device","userCode":"ABCD-1234"}}'
            if test -f wait; then read -r request; exit 6; fi
            touch signed-in
            echo '{"jsonrpc":"2.0","method":"account/loginCompleted","params":{"outcome":"granted"}}' ;;
          *'"account/logout"'*)
            mv signed-in signed-out
            echo '{"jsonrpc":"2.0","id":3,"result":{"credentialRequired":true,"state":"loggedOut"}}' ;;
          *) exit 7 ;;
        esac
        """#
        try script.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let memory = InMemorySecretStore()
        return MuseAccounts(home: home, executable: { helper }, readKey: { memory.value(for: "meta-api") }, writeKey: { value in
            if let value { try memory.set(value, for: "meta-api") } else { memory.remove("meta-api") }
        })
    }

    @Test func deviceLoginAndKeyLifecycleOverHostSocket() async throws {
        let host = try ScratchServer()
        defer { host.stop() }
        let accounts = try fixture(host.dir)
        let store = MuseAccountStore(accounts: accounts)
        let pi = host.server.pi
        HostStores(mcp: MCPStore(dependencies: .app(pi: pi, openURL: { _ in }, copy: { _ in })),
                   subagents: { SubagentDefinitionsModel(pi: pi) }, piAuth: PiAuthStore(pi: pi), yourPi: YourPiModel(pi: pi),
                   remoteSignIns: RemoteSignIns(), muse: store).serve(on: host.server)
        let socket = host.dir.appendingPathComponent("h.sock").path
        let tokenURL = host.dir.appendingPathComponent("remote-token")
        try host.server.startLocalListener(path: socket, tokenURL: tokenURL)
        let token = try String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let client = RemoteHostClient(localSocket: socket)
        _ = try await client.connect(host: "", port: 0, token: token, clientName: "Shepherd")
        defer { client.disconnect() }
        func perform(_ provider: String, _ action: HarnessAccountAction) async throws -> RemoteHostConfigResult {
            try await client.hostConfig(.harnessAccount(harness: "muse", provider: provider, action: action))
        }
        func login() async throws -> UUID {
            guard case .signIn(let progress) = try await perform("meta", .signIn) else { throw RemoteCreateAgentError("Expected login") }
            return progress.id
        }
        let wait = host.dir.appendingPathComponent("wait")
        try Data().write(to: wait)
        let first = try await login()
        try await eventuallyAsync("the initiating client's device code") {
            guard case .signIn(let progress) = try await client.hostConfig(.signIn(id: first, action: .poll)) else { return false }
            return progress.phase == .waiting && progress.authorizationURL == "https://dev.meta.ai/device" && progress.deviceCode == "ABCD-1234"
        }
        _ = try await client.hostConfig(.signIn(id: first, action: .cancel))
        try await eventuallyOnMain("release the cancelled login") { !store.pending }
        try FileManager.default.removeItem(at: wait)
        #expect(try accounts.environment().isEmpty)
        let saved = try await perform("meta-api", .saveKey("fixture-secret"))
        #expect(!String(decoding: try JSONEncoder().encode(saved), as: UTF8.self).contains("fixture-secret"))
        await #expect(throws: RemoteHostClientError.self) { try await perform("meta-api", .saveKey("$META_API_KEY")) }
        await #expect(throws: RemoteHostClientError.self) { try await perform("meta", .saveKey("wrong-lane")) }
        #expect(try accounts.environment() == ["META_API_KEY": "fixture-secret"])
        let second = try await login()
        try await eventuallyAsync("the completed login without the challenge") {
            guard case .signIn(let progress) = try await client.hostConfig(.signIn(id: second, action: .poll)) else { return false }
            return progress.phase == .done && progress.authorizationURL == nil && progress.deviceCode == nil
        }
        guard case .providers(let rows) = try await client.hostInventory(.harnessAccounts(harness: "muse")) else {
            Issue.record("Expected Muse accounts"); return
        }
        #expect(rows.map(\.auth) == [.signedIn, .apiKey])
        guard case .providers(let after) = try await perform("meta", .signOut) else { Issue.record("Expected sign-out"); return }
        #expect(after.map(\.auth) == [.notSignedIn, .apiKey])
        _ = try await perform("meta-api", .signOut)
        #expect(try accounts.environment().isEmpty)
    }

    @Test func unsupportedAndSharedKeyStatesRefuseMutations() throws {
        let home = try makeScratchDirectory("muse-refusal")
        defer { try? FileManager.default.removeItem(at: home) }
        let accounts = try fixture(home)
        for marker in ["unsupported", "shared-key"] {
            let file = home.appendingPathComponent(marker)
            try Data().write(to: file)
            #expect(accounts.inventory().first?.problem != nil)
            #expect(throws: RemoteCreateAgentError.self) { try accounts.logout() }
            #expect(throws: RemoteCreateAgentError.self) { try accounts.login { _, _ in Issue.record("Unexpected challenge") } }
            #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent("unexpected").path))
            #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent("signed-in").path))
            try FileManager.default.removeItem(at: file)
        }
        for url in ["https://meta.ai/device", "https://accounts.meta.com/verify"] { #expect(MuseAccounts.accepts(url)) }
        for url in ["http://meta.ai", "https://meta.ai.evil.invalid", "https://notmeta.com", "https://x@meta.ai", "https://meta.com:8443"] {
            #expect(!MuseAccounts.accepts(url))
        }
    }
}
