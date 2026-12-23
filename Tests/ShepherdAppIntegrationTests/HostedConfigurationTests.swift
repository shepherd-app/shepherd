import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport
import Testing
@testable import ShepherdApp

/// Settings ▸ MCP and Subagents served by the background host with no app (`HostStores.serve`):
/// a client over `host.sock` reads the inventory and changes it through the host's stores.
@Suite("Configuration hosted with no app", .mainActorExclusive)
@MainActor
struct HostedConfigurationTests {
    @Test func browserSignInCanCancelRetryFinishAndSignOut() async throws {
        let runs = RemoteSignIns()
        let opened = InMemorySecretStore()
        let account = InMemorySecretStore()
        let login = KestrelAccountStore.Login(id: "openai", name: "OpenAI", status: {
            account.value(for: "email")
        }, start: { answers, open in
            guard await open(URL(string: "https://example.invalid/login")!) else { throw CancellationError() }
            try opened.set("waiting", for: "openai")
            for await code in answers where code == "finish" {
                try Task.checkCancellation()
                try account.set("alex@example.com", for: "email")
                return
            }
            throw CancellationError()
        }, logout: { account.remove("email") })
        let store = KestrelAccountStore(secrets: InMemorySecretStore(), logins: [login], environment: [:]) { _, _ in }
        var changes = 0
        store.didChange = { changes += 1 }
        func begin() async throws -> UUID {
            guard case .signIn(let run) = try await store.perform(.signIn, provider: "openai", runs: runs) else {
                throw RemoteCreateAgentError("Expected interactive login")
            }
            return run.id
        }
        let first = try await begin()
        _ = try await runs.act(first, .cancel)
        try await eventuallyOnMain("the cancelled authorization to release its slot") { !store.pending.contains("openai") }
        #expect(account.value(for: "email") == nil)
        #expect(changes == 0)
        opened.remove("openai")
        let second = try await begin()
        try await eventuallyOnMain("the browser link") { opened.value(for: "openai") != nil }
        let waiting = try await runs.act(second, .poll)
        #expect(waiting.authorizationURL == "https://example.invalid/login" && waiting.wantsCode)
        _ = try await runs.act(second, .complete("finish"))
        try await eventuallyOnMain("the changed model listing") { changes == 1 }
        let done = try await runs.act(second, .poll)
        #expect(done.phase == .done && done.authorizationURL == nil)
        let rows = await store.inventory()
        #expect(rows.first?.detail == "ChatGPT · alex@example.com")
        _ = try await store.perform(.signOut, provider: "openai", runs: runs)
        #expect(changes == 2)
        #expect(account.value(for: "email") == nil)
    }

    @Test func kestrelCredentialsStayOnTheHostAndInvalidChangesKeepTheOldKey() async throws {
        let host = try ScratchServer()
        defer { host.stop() }
        let secrets = InMemorySecretStore()
        let account = KestrelAccountStore(secrets: secrets, logins: [], environment: [:]) { value, provider in
            guard provider == "openai-api", value == "fixture-good" else { throw RemoteCreateAgentError("fixture-secret") }
        }
        let pi = host.server.pi
        HostStores(mcp: MCPStore(dependencies: .app(pi: pi, openURL: { _ in }, copy: { _ in })),
                   subagents: { SubagentDefinitionsModel(pi: pi) }, piAuth: PiAuthStore(pi: pi), yourPi: YourPiModel(pi: pi),
                   remoteSignIns: RemoteSignIns(), kestrel: account).serve(on: host.server)
        var keyChanges: [String] = []
        let restartThreads = account.keyChanged
        account.keyChanged = { keyChanges.append($0); restartThreads($0) }
        let socket = host.dir.appendingPathComponent("h.sock").path
        let tokenURL = host.dir.appendingPathComponent("remote-token")
        try host.server.startLocalListener(path: socket, tokenURL: tokenURL)
        let token = try String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let client = RemoteHostClient(localSocket: socket)
        _ = try await client.connect(host: "", port: 0, token: token, clientName: "Shepherd")
        defer { client.disconnect() }
        let saved = try await client.hostConfig(.harnessAccount(harness: "kestrel", provider: "openai-api", action: .saveKey("fixture-good")))
        #expect(!String(decoding: try JSONEncoder().encode(saved), as: UTF8.self).contains("fixture-good"))
        guard case .providers(let rows) = try await client.hostInventory(.harnessAccounts(harness: "kestrel")) else {
            Issue.record("Missing accounts"); return
        }
        #expect(rows.first { $0.id == "openai-api" }?.auth == .apiKey)
        #expect(rows.first { $0.id == "opencode-go" }?.name == "OpenCode Go")
        try secrets.set("go-fixture", for: "opencode-go")
        #expect(KestrelAccountStore.engineKeys(arguments: ["--provider", "opencode-go"], store: secrets) == ["opencode-go": "go-fixture"])
        #expect(KestrelAccountStore.engineKeys(arguments: ["--provider", "opencode-go", "--base-url", "https://example.org"], store: secrets).isEmpty)
        for harness in ["kestrel", "pi", "unknown"] {
            do {
                _ = try await client.hostConfig(.harnessAccount(harness: harness, provider: "openai-api", action: .saveKey("fixture-secret")))
                Issue.record("Unexpectedly accepted a bad key")
            } catch RemoteHostClientError.rejected(_, let message) {
                #expect(!message.contains("fixture-secret"))
            }
        }
        #expect(secrets.value(for: "openai-api") == "fixture-good")
        _ = try await client.hostConfig(.harnessAccount(harness: "kestrel", provider: "openai-api", action: .signOut))
        #expect(secrets.value(for: "openai-api") == nil)
        #expect(keyChanges == ["openai-api", "openai-api"], "a saved and a removed key, never a refused one")
    }

    @Test func aClientEditsTheHostsMCPServersAndSubagentProfiles() async throws {
        let host = try ScratchServer()
        defer { host.stop() }
        let secrets = InMemorySecretStore()
        let cli = MCPSettingsControlTests.RecordingCLI()
        cli.list = MCPSettingsControlTests.listJSON([("linear", "connected", ["search"])])
        let mcp = try MCPSettingsControlTests.store(config: #"{ "mcpServers": {} }"#, cli: cli,
                                                    pasteboard: MCPSettingsControlTests.Pasteboard(), secrets: secrets)
        let subagents = SubagentDefinitionsModel(store: try SubagentFixtures.store(in: host.dir))
        HostStores(mcp: mcp, subagents: { subagents }, piAuth: PiAuthStore(pi: host.server.pi), yourPi: YourPiModel(pi: host.server.pi),
                   remoteSignIns: RemoteSignIns()).serve(on: host.server)

        let socket = host.dir.appendingPathComponent("h.sock").path
        let tokenURL = host.dir.appendingPathComponent("remote-token")
        try host.server.startLocalListener(path: socket, tokenURL: tokenURL)
        let token = try String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let client = RemoteHostClient(localSocket: socket)
        _ = try await client.connect(host: "", port: 0, token: token, clientName: "Shepherd")
        defer { client.disconnect() }

        let secret = "lin_live_0123456789"
        _ = try await client.hostConfig(.mcpSave(
            json: #"{"mcpServers":{"linear":{"command":"npx","args":["linear-mcp"],"env":{"LINEAR_API_KEY":"typed"}}}}"#,
            secrets: ["LINEAR_API_KEY": secret], replacing: nil))
        #expect(secrets.value(for: "secret/linear/LINEAR_API_KEY") == secret)
        guard case .mcp(let inventory) = try await client.hostInventory(.mcp) else { Issue.record("expected the servers"); return }
        #expect(inventory.servers.map(\.name) == ["linear"])

        let text = "---\nname: remote\ndescription: Made on the phone\ntools: [read]\n---\nRead the code.\n"
        _ = try await client.hostConfig(.subagentSave(file: "remote.md", text: text, fingerprint: nil))
        guard case .subagents(let profiles) = try await client.hostInventory(.subagents) else { Issue.record("expected the profiles"); return }
        #expect(profiles.contains { $0.file == "remote.md" && $0.description == "Made on the phone" })
    }
}
