import Darwin
import Foundation
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport
import Testing
@testable import ShepherdApp

@Suite("Codex accounts on the host", .mainActorExclusive)
@MainActor
struct CodexAccountTests {
    // Only a scratch script. Never invoke Codex, a sign-in or the Keychain.
    private func fixture(_ home: URL) throws -> CodexAccounts {
        let helper = home.appendingPathComponent("codex-fixture")
        let script = #"""
        #!/bin/sh
        set -eu
        test "$1" = app-server && test -z "${OPENAI_API_KEY+x}" && test "$CODEX_HOME" -ef "$PWD" || exit 1
        case "$*" in *'mcp_oauth_credentials_store="file"'*'features.plugins=false'*) ;; *) exit 1 ;; esac
        echo $$ >> pids
        read -r request
        case "$request" in *'"initialize"'*) ;; *) exit 2 ;; esac
        echo '{"id":1,"result":{"userAgent":"fixture"}}'
        read -r notification
        case "$notification" in *'"initialized"'*) ;; *) exit 3 ;; esac
        read -r request
        case "$request" in
          *'account/read'*)
            if test -f key; then echo '{"id":2,"result":{"account":{"type":"apiKey"},"requiresOpenaiAuth":true}}'
            elif test -f chatgpt; then
              echo '{"id":2,"result":{"account":{"type":"chatgpt","email":"sam.rivera@example.com","planType":"plus"},"requiresOpenaiAuth":true}}'
            else echo '{"id":2,"result":{"account":null,"requiresOpenaiAuth":true}}'; fi
            read -r request || exit 0
            case "$request" in
              *'account/rateLimits/read'*)
                echo '{"id":3,"result":{"rateLimits":{"primary":{"usedPercent":38,"windowDurationMins":300,"resetsAt":1800000000},"secondary":{"usedPercent":16,"windowDurationMins":10080,"resetsAt":null}}}}' ;;
              *'account/logout'*) rm -f chatgpt key; echo '{"id":3,"result":{}}' ;;
              *) exit 4 ;;
            esac ;;
          *'account/login/start'*)
            case "$request" in
              *'"apiKey"'*)
                case "$request" in
                  *refused*) echo '{"id":2,"error":{"code":-32600,"message":"refused fixture-secret"}}' ;;
                  *) touch key; rm -f chatgpt; echo '{"id":2,"result":{"type":"apiKey"}}' ;;
                esac
                exit 0 ;;
            esac
            url=https://auth.openai.com/codex/device
            if test -f bad-address; then url=https://auth.openai.com.evil.invalid/device; fi
            case "$request" in
              *chatgptDeviceCode*) echo '{"id":2,"result":{"type":"chatgptDeviceCode","loginId":"L1","verificationUrl":"'"$url"'","userCode":"ABCD-1234"}}' ;;
              *) echo '{"id":2,"result":{"type":"chatgpt","loginId":"L1","authUrl":"'"$url"'"}}' ;;
            esac
            echo '{"method":"account/login/completed","params":{"loginId":"other","success":true}}'
            if test -f wait; then
              read -r request
              case "$request" in *'account/login/cancel'*'L1'*|*'L1'*'account/login/cancel'*) touch cancelled ;; *) exit 5 ;; esac
              echo '{"id":3,"result":{"status":"canceled"}}'
              exit 0
            fi
            touch chatgpt; rm -f key
            echo '{"method":"account/login/completed","params":{"loginId":"L1","success":true,"error":null}}' ;;
          *) exit 7 ;;
        esac
        """#
        try script.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        return CodexAccounts(home: home, executable: { helper })
    }

    private func running(_ home: URL) -> [pid_t] {
        let text = (try? String(contentsOf: home.appendingPathComponent("pids"), encoding: .utf8)) ?? ""
        return text.split(separator: "\n").compactMap { pid_t($0) }.filter { kill($0, 0) == 0 }
    }

    @Test func signInsKeyAndSignOutOverHostSocket() async throws {
        let host = try ScratchServer()
        defer { host.stop() }
        let home = host.dir.appendingPathComponent("codex", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let store = CodexAccountStore(accounts: try fixture(home))
        let pi = host.server.pi
        HostStores(mcp: MCPStore(dependencies: .app(pi: pi, openURL: { _ in }, copy: { _ in })),
                   subagents: { SubagentDefinitionsModel(pi: pi) }, piAuth: PiAuthStore(pi: pi), yourPi: YourPiModel(pi: pi),
                   remoteSignIns: RemoteSignIns(), codex: store).serve(on: host.server)
        let socket = host.dir.appendingPathComponent("h.sock").path
        let tokenURL = host.dir.appendingPathComponent("remote-token")
        try host.server.startLocalListener(path: socket, tokenURL: tokenURL)
        let token = try String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let client = RemoteHostClient(localSocket: socket)
        _ = try await client.connect(host: "", port: 0, token: token, clientName: "Shepherd")
        defer { client.disconnect() }
        var replies = ""
        func perform(_ provider: String, _ action: HarnessAccountAction) async throws -> RemoteHostConfigResult {
            let result = try await client.hostConfig(.harnessAccount(harness: "codex", provider: provider, action: action))
            replies += String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
            return result
        }
        func signIn(_ action: HarnessAccountAction) async throws -> UUID {
            guard case .signIn(let progress) = try await perform("openai", action) else { throw RemoteCreateAgentError("Expected sign-in") }
            return progress.id
        }
        func progress(_ id: UUID) async throws -> HostSignInProgress {
            guard case .signIn(let progress) = try await client.hostConfig(.signIn(id: id, action: .poll)) else {
                throw RemoteCreateAgentError("Expected sign-in")
            }
            replies += String(decoding: try JSONEncoder().encode(progress), as: UTF8.self)
            return progress
        }
        func rows() async throws -> [HostProviderStatus] {
            guard case .providers(let rows) = try await client.hostInventory(.harnessAccounts(harness: "codex")) else {
                throw RemoteCreateAgentError("Expected Codex accounts")
            }
            replies += String(decoding: try JSONEncoder().encode(rows), as: UTF8.self)
            return rows
        }

        let wait = home.appendingPathComponent("wait")
        try Data().write(to: wait)
        let first = try await signIn(.signIn)
        try await eventuallyAsync("the device code") {
            let now = try await progress(first)
            return now.phase == .waiting && now.deviceCode == "ABCD-1234" && now.authorizationURL == "https://auth.openai.com/codex/device"
        }
        _ = try await client.hostConfig(.signIn(id: first, action: .cancel))
        try await eventuallyOnMain("release the cancelled sign-in") { !store.pending }
        #expect(FileManager.default.fileExists(atPath: home.appendingPathComponent("cancelled").path))
        #expect(try await rows().map(\.auth) == [.notSignedIn, .notSignedIn])
        try FileManager.default.removeItem(at: wait)

        let second = try await signIn(.signInInBrowser)
        try await eventuallyAsync("the browser sign-in") { try await progress(second).phase == .done }
        let signedIn = try await rows()
        #expect(signedIn.map(\.auth) == [.signedIn, .notSignedIn])
        #expect(signedIn.first?.detail == "ChatGPT Plus")
        #expect(signedIn.first?.usage?.map(\.name) == ["5-hour", "Week"])
        #expect(CodexAccount.replaces(signedIn[1], among: signedIn) == "This replaces your ChatGPT sign-in.")

        await #expect(throws: RemoteHostClientError.self) { try await perform("openai-api", .saveKey("$OPENAI_API_KEY")) }
        await #expect(throws: RemoteHostClientError.self) { try await perform("openai-api", .saveKey("refused-fixture-secret")) }
        await #expect(throws: RemoteHostClientError.self) { try await perform("openai", .saveKey("wrong-row")) }
        guard case .providers(let keyed) = try await perform("openai-api", .saveKey("fixture-secret")) else {
            Issue.record("Expected Codex accounts"); return
        }
        #expect(keyed.map(\.auth) == [.notSignedIn, .apiKey])
        // Signing out the other kind's row leaves the key.
        guard case .providers(let kept) = try await perform("openai", .signOut) else { Issue.record("Expected accounts"); return }
        #expect(kept.map(\.auth) == [.notSignedIn, .apiKey])
        guard case .providers(let out) = try await perform("openai-api", .signOut) else { Issue.record("Expected accounts"); return }
        #expect(out.map(\.auth) == [.notSignedIn, .notSignedIn])

        try Data().write(to: home.appendingPathComponent("bad-address"))
        let refused = try await signIn(.signIn)
        try await eventuallyAsync("the refused address") { try await progress(refused).phase == .failed }

        // A client that goes away without cancelling leaves a sign-in running: the next change ends it.
        try FileManager.default.removeItem(at: home.appendingPathComponent("bad-address"))
        try Data().write(to: wait)
        func abandoned() async throws -> UUID {
            let id = try await signIn(.signIn)
            try await eventuallyAsync("the device code") { try await progress(id).phase == .waiting }
            return id
        }
        _ = try await abandoned()
        let held = running(home)
        #expect(held.count == 1)
        _ = try await abandoned()
        #expect(running(home).allSatisfy { !held.contains($0) })
        // A request that means nothing leaves it alone.
        let third = try await abandoned()
        await #expect(throws: RemoteHostClientError.self) { try await perform("openai", .saveKey("wrong-row")) }
        #expect(try await progress(third).phase == .waiting)
        guard case .providers(let replaced) = try await perform("openai-api", .saveKey("fixture-secret")) else {
            Issue.record("Expected Codex accounts"); return
        }
        #expect(replaced.map(\.auth) == [.notSignedIn, .apiKey])
        #expect(try await progress(third).phase == .failed)

        #expect(!replies.contains("sam.rivera@example.com"))
        #expect(!replies.contains("fixture-secret"))
        #expect(!replies.contains("evil.invalid"))
        try await eventuallyOnMain("no process is left") { !store.pending && running(home).isEmpty }
    }
}
