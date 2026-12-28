import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdSessions
import ShepherdUI
import ShepherdTestKit
import ShepherdTestSupport
@testable import ShepherdApp

/// pi's `mcp` subcommands, scripted: records what Settings ran and with which environment, and answers
/// from `reply` (its lines are heard as they would be streamed). `blocks` makes `login` wait for its
/// task to be cancelled, as pi waits for a browser.
final class FakeMCPCLI: MCPCLI, @unchecked Sendable {
    struct Call: Equatable {
        var arguments: [String]
        var environment: [String: String]
        var timeout: TimeInterval = 0
    }

    private let lock = NSLock()
    private var recorded: [Call] = []
    var reply: @Sendable ([String]) -> (lines: [String], result: MCPCLIResult) = { _ in ([], MCPCLIResult(status: 0, stdout: "", stderr: "")) }
    var blocksLogin = false
    /// Where the fake reports: every call, and the login's lifecycle while it blocks.
    var state = MCPHarnessState()

    var calls: [Call] { lock.withLock { recorded } }

    func run(_ arguments: [String], environment: [String: String], timeout: TimeInterval,
             onLine: (@Sendable (String) -> Void)?) async -> MCPCLIResult {
        lock.withLock { recorded.append(Call(arguments: arguments, environment: environment, timeout: timeout)) }
        state.noteCall()
        let answer = reply(arguments)
        for line in answer.lines { onLine?(line) }
        if blocksLogin, arguments.first == "login" {
            // Simulated pi waiting for a browser: suspends with no sleep until the flow's
            // task is cancelled, then answers a late success. The flow has already been
            // cancelled by then, so the test proves it discards a success arriving after
            // cancel; if cancellation never reached the fake, the wait would never return
            // and the test would time out waiting for cancellation.
            state.loginEntered.open()
            await state.loginGate.wait()
            state.loginCancelled.open()
            return MCPCLIResult(status: 0, stdout: "Signed in to MCP server \"notion\" (3 tools).\n", stderr: "")
        }
        return answer.result
    }

    /// `pi mcp list --json` printing `servers`, one `(name, state, tools, error)` each.
    static func list(_ servers: [(name: String, state: String, tools: [String], error: String?)], errors: [String] = []) -> MCPCLIResult {
        let items = servers.map { server -> [String: Any] in
            var item: [String: Any] = ["name": server.name, "scope": "global", "enabled": server.state != "disabled", "exposure": "deferred",
                                       "transport": "x", "state": server.state, "tools": server.tools]
            if let error = server.error { item["error"] = error }
            return item
        }
        let data = (try? JSONSerialization.data(withJSONObject: ["servers": items, "errors": errors])) ?? Data()
        return MCPCLIResult(status: 0, stdout: String(decoding: data, as: UTF8.self), stderr: "")
    }
}

/// What the store's dependencies read and write, which a test changes while the store runs.
final class MCPHarnessState: @unchecked Sendable {
    private let lock = NSLock()
    private var _prepareProblem: String?
    private var _auth: Data?
    private var _written: [Data] = []
    private var _opened: [URL] = []

    var prepareProblem: String? {
        get { lock.withLock { _prepareProblem } }
        set { lock.withLock { _prepareProblem = newValue } }
    }
    var auth: Data? {
        get { lock.withLock { _auth } }
        set { lock.withLock { _auth = newValue } }
    }
    var written: [Data] { lock.withLock { _written } }
    var opened: [URL] { lock.withLock { _opened } }
    func write(_ data: Data) { lock.withLock { _written.append(data) } }
    func open(_ url: URL) { lock.withLock { _opened.append(url) } }

    /// The fake login's lifecycle while it blocks: entered, then cancelled.
    let loginEntered = Gate()
    let loginCancelled = Gate()
    /// The fake's own suspension while it models pi waiting for a browser.
    let loginGate = Gate()
    /// Every fake call, in order; the stream never drops, so a test that starts late still sees all.
    private let callNotes = AsyncStream<Void>.makeStream()
    var callNotifications: AsyncStream<Void> { callNotes.0 }
    func noteCall() { callNotes.1.yield() }
}

@MainActor
final class MCPStoreHarness {
    let store: MCPStore
    let cli: FakeMCPCLI
    let secrets: InMemorySecretStore
    let state = MCPHarnessState()

    init(config: String?, secrets: InMemorySecretStore = InMemorySecretStore(), cli: FakeMCPCLI = FakeMCPCLI(), prepareProblem: String? = nil) throws {
        let directory = try makeScratchDirectory()
        let url = directory.appendingPathComponent("mcp.json")
        if let config { try Data(config.utf8).write(to: url) }
        self.cli = cli
        self.secrets = secrets
        let state = state
        cli.state = state
        state.prepareProblem = prepareProblem
        var dependencies = MCPStore.Dependencies(
            file: MCPConfigFile(url: url), secrets: secrets, http: URLSessionHTTP(), cli: cli,
            preparePi: { state.prepareProblem }, authData: { state.auth },
            openURL: { state.open($0) }, copy: { _ in }, now: { MCPFixtures.now })
        dependencies.userHome = "/Users/test"
        dependencies.writePiConfig = { state.write($0) }
        store = MCPStore(dependencies: dependencies)
    }

    var written: [Data] { state.written }
    var opened: [URL] { state.opened }
    var auth: Data? {
        get { state.auth }
        set { state.auth = newValue }
    }
    var rows: [MCPServerRowModel] { store.rows }

    func row(_ name: String) throws -> MCPServerRowModel { try #require(store.rows.first { $0.name == name }) }
}

@MainActor
enum MCPFixtures {
    static let now = Date(timeIntervalSince1970: 1_790_000_000)

    static func harness(_ config: String? = MCPBoardConfig.json, secrets: InMemorySecretStore = InMemorySecretStore(),
                        cli: FakeMCPCLI = FakeMCPCLI(), prepareProblem: String? = nil) throws -> MCPStoreHarness {
        try MCPStoreHarness(config: config, secrets: secrets, cli: cli, prepareProblem: prepareProblem)
    }

    static func store(_ config: String? = MCPBoardConfig.json, secrets: InMemorySecretStore = InMemorySecretStore()) throws -> MCPStore {
        try harness(config, secrets: secrets).store
    }
}

@Suite("MCP store")
@MainActor
struct MCPStoreTests {
    private func row(_ store: MCPStore, _ name: String) throws -> MCPServerRowModel {
        try #require(store.rows.first { $0.name == name })
    }

    @Test func theBoardsServersReadWithTheirSignInColumn() throws {
        let secrets = InMemorySecretStore(["secret/postgres/DATABASE_URI": "postgres://db"])
        let store = try MCPFixtures.store(secrets: secrets)
        // In the file's order, as the board lists them.
        #expect(store.rows.map(\.name) == ["linear", "sentry", "notion", "github", "postgres", "playwright", "grafana"])
        #expect(try row(store, "github").signIn == .variable("$GITHUB_TOKEN"))
        #expect(try row(store, "postgres").signIn == .secret("DATABASE_URI"))
        #expect(try row(store, "playwright").signIn == .none)
        // grafana's token isn't in Keychain: the row asks for it before counting variables.
        #expect(try row(store, "grafana").signIn == .missingSecret("GRAFANA_SERVICE_ACCOUNT_TOKEN"))
        try secrets.set("t", for: "secret/grafana/GRAFANA_SERVICE_ACCOUNT_TOKEN")
        store.reload()
        store.rebuild()
        #expect(try row(store, "grafana").signIn == .variables(2))
        #expect(try row(store, "postgres").endpoint == "uvx postgres-mcp --access-mode=restricted")
        #expect(try row(store, "linear").kind == .remote)
        #expect(try row(store, "linear").tools == nil, "nothing is known until pi has been asked")
    }

    // MARK: What pi reports

    @Test func aRowShowsWhatPiListedForItsServer() async throws {
        let cli = FakeMCPCLI()
        cli.reply = { _ in ([], FakeMCPCLI.list([
            (name: "linear", state: "connected", tools: ["list_issues", "create_issue", "get_issue"], error: nil),
            (name: "sentry", state: "needs-auth", tools: [], error: nil),
            (name: "notion", state: "failed", tools: [], error: "fetch failed\nconnect ECONNREFUSED"),
            (name: "github", state: "connected", tools: ["search"], error: nil),
            (name: "postgres", state: "disconnected", tools: [], error: nil),
            (name: "playwright", state: "disabled", tools: [], error: nil),
        ])) }
        let secrets = InMemorySecretStore(["secret/postgres/DATABASE_URI": "x", "secret/grafana/GRAFANA_SERVICE_ACCOUNT_TOKEN": "y"])
        let harness = try MCPFixtures.harness(secrets: secrets, cli: cli)
        harness.store.refresh()
        #expect(harness.rows.first?.status == .starting, "while pi is being asked, nothing is claimed")
        await harness.store.settle()
        let store = harness.store
        #expect(try row(store, "linear").status == .connected)
        #expect(try row(store, "linear").tools == 3)
        #expect(try row(store, "sentry").status == .needsYou)
        #expect(try row(store, "sentry").signIn == .signIn)
        #expect(try row(store, "notion").status == .error)
        #expect(try row(store, "notion").note == .error("fetch failed"), "a row shows the first line; the detail has the rest")
        #expect(store.details["notion"]?.message == "fetch failed\nconnect ECONNREFUSED")
        #expect(try row(store, "github").status == .connected)
        #expect(try row(store, "postgres").status == .idle)
        #expect(try row(store, "grafana").status == .idle, "pi listed nothing for it")
        #expect(store.connectedCount == 2)
        #expect(store.count(.connected) == 2 && store.count(.needsYou) == 2)
        #expect(store.details["linear"]?.toolNames == ["list_issues", "create_issue", "get_issue"])
        #expect(store.details["linear"]?.hosts == [.init(name: "This Mac", detail: "connected", mark: .done)])
    }

    @Test func pisSignInShowsAsSignedInAndNeedsYouWhenItIsGone() async throws {
        let cli = FakeMCPCLI()
        cli.reply = { _ in ([], FakeMCPCLI.list([(name: "linear", state: "connected", tools: ["a"], error: nil)])) }
        let harness = try MCPFixtures.harness(cli: cli)
        harness.auth = Data(#"{"mcp__linear|https://mcp.linear.app/mcp": {"serverUrl": "https://mcp.linear.app/mcp"}}"#.utf8)
        harness.store.refresh()
        await harness.store.settle()
        #expect(try row(harness.store, "linear").signIn == .account("Signed in"))
        // The sign-in is every Mac's in the fleet (it is a unit of the fleet's store).
        #expect(harness.store.details["linear"]?.signIn == .signedIn(account: nil, scopes: [], note: "OAuth · kept fresh by pi · shared across the fleet"))
        // Another server of the same name and a different URL is not the same sign-in.
        harness.auth = Data(#"{"mcp__linear|https://elsewhere/mcp": {}}"#.utf8)
        harness.store.refresh()
        await harness.store.settle()
        #expect(try row(harness.store, "linear").signIn == .none)
    }

    @Test func listRunsWithThePiFileWrittenAndTheSecretsInItsEnvironment() async throws {
        let secrets = InMemorySecretStore(["secret/postgres/DATABASE_URI": "postgres://db", "secret/grafana/GRAFANA_SERVICE_ACCOUNT_TOKEN": "glsa"])
        let cli = FakeMCPCLI()
        cli.reply = { _ in ([], FakeMCPCLI.list([])) }
        let harness = try MCPFixtures.harness(secrets: secrets, cli: cli)
        harness.store.refresh()
        await harness.store.settle()
        let call = try #require(cli.calls.first)
        #expect(call.arguments == ["list", "--json"])
        #expect(call.environment["SHEPHERD_MCP_SECRET_POSTGRES_DATABASE_URI"] == "postgres://db")
        #expect(call.environment["SHEPHERD_MCP_SECRET_GRAFANA_GRAFANA_SERVICE_ACCOUNT_TOKEN"] == "glsa")
        #expect(Set((call.environment[PiHome.mcpSecretNamesKey] ?? "").split(separator: " ").map(String.init)) == [
            "SHEPHERD_MCP_SECRET_POSTGRES_DATABASE_URI", "SHEPHERD_MCP_SECRET_GRAFANA_GRAFANA_SERVICE_ACCOUNT_TOKEN",
        ])
        let file = String(decoding: try #require(harness.written.last), as: UTF8.self)
        #expect(file.contains("\"linear\"") && file.contains("\"exposure\": \"codemode\""))
        #expect(!file.contains("postgres://db") && !file.contains("glsa"), "no secret value reaches pi's file")
    }

    @Test func aHomeThatIsNotReadyRunsNothingAndSaysWhy() async throws {
        let harness = try MCPFixtures.harness(prepareProblem: "Shepherd's pi home overlaps your pi.")
        harness.store.refresh()
        await harness.store.settle()
        #expect(harness.cli.calls.isEmpty)
        #expect(harness.written.isEmpty, "nothing of Shepherd's is written into a home that fails its guards")
        #expect(harness.store.problem == "Shepherd's pi home overlaps your pi.")
    }

    @Test func aCommandThatFailsToRunIsShownOnThePageNotOnTheRows() async throws {
        let cli = FakeMCPCLI()
        cli.reply = { _ in ([], MCPCLIResult(status: 1, stdout: "", stderr: "Error: boom")) }
        let harness = try MCPFixtures.harness(cli: cli)
        harness.store.refresh()
        await harness.store.settle()
        #expect(harness.store.problem == "Couldn’t check the servers: Error: boom")
        #expect(try row(harness.store, "linear").status == .idle)
        cli.reply = { _ in ([], FakeMCPCLI.list([(name: "linear", state: "connected", tools: [], error: nil)])) }
        harness.store.refresh()
        await harness.store.settle()
        #expect(harness.store.problem == nil, "a good answer clears it")
    }

    @Test func aListPiDoesNotAnswerInTimeIsAskedWithItsBoundAndShownAsSuch() async throws {
        let cli = FakeMCPCLI()
        cli.reply = { _ in ([], MCPCLIResult(status: 143, stdout: "", stderr: "", timedOut: true)) }
        let harness = try MCPFixtures.harness(cli: cli)
        harness.store.refresh()
        await harness.store.settle()
        #expect(cli.calls.map(\.timeout) == [MCPStore.listTimeout] && MCPStore.listTimeout == 45)
        #expect(harness.store.problem == "Couldn’t check the servers: pi didn’t answer in 45 seconds.")
        #expect(try row(harness.store, "linear").status == .idle, "the rows stay as they were, not failed")
    }

    @Test func serversPiCannotRunSayWhyOnTheirRowsAndAreNotCounted() async throws {
        let config = #"{"mcpServers": {"old": {"type": "sse", "url": "https://x.example.com/sse"}, "fine": {"command": "x"}}}"#
        let cli = FakeMCPCLI()
        cli.reply = { _ in ([], FakeMCPCLI.list([(name: "fine", state: "connected", tools: ["a"], error: nil)])) }
        let harness = try MCPFixtures.harness(config, cli: cli)
        harness.store.refresh()
        await harness.store.settle()
        let old = try row(harness.store, "old")
        #expect(old.status == .error)
        if case .error(let text)? = old.note { #expect(text.contains("Streamable HTTP")) } else { Issue.record("no reason on the row") }
        #expect(harness.store.details["old"]?.hosts.first?.detail == "can’t run")
        #expect(harness.store.connectedCount == 1)
        #expect(!String(decoding: try #require(harness.written.last), as: UTF8.self).contains("\"old\""))
    }

    @Test func askingAgainWhileOneRunsRunsOnceMoreAfterIt() async throws {
        let cli = FakeMCPCLI()
        cli.reply = { _ in ([], FakeMCPCLI.list([])) }
        let harness = try MCPFixtures.harness(cli: cli)
        harness.store.refresh()
        harness.store.refresh()
        harness.store.refresh()
        await harness.store.settle()
        #expect(cli.calls.count == 2, "three asks while one runs make one more run, not three")
    }

    @Test func aFreshListIsNotAskedForAgainUntilTheFileChangesOrItGrowsStale() async throws {
        let cli = FakeMCPCLI()
        cli.reply = { _ in ([], FakeMCPCLI.list([(name: "linear", state: "connected", tools: [], error: nil)])) }
        let harness = try MCPFixtures.harness(cli: cli)
        harness.store.refreshIfStale()
        await harness.store.settle()
        harness.store.refreshIfStale()
        await harness.store.settle()
        #expect(cli.calls.count == 1)
        harness.store.setEnabled("sentry", false)
        harness.store.refreshIfStale()
        await harness.store.settle()
        #expect(cli.calls.count == 2, "a changed file is asked about again")
    }

    @Test func switchingAServerOnAsksPiAndSwitchingItOffDoesNot() async throws {
        let cli = FakeMCPCLI()
        cli.reply = { _ in ([], FakeMCPCLI.list([])) }
        let harness = try MCPFixtures.harness(cli: cli)
        harness.store.setEnabled("linear", false)
        await harness.store.settle()
        #expect(cli.calls.isEmpty)
        #expect(try row(harness.store, "linear").status == .off)
        harness.store.setEnabled("linear", true)
        await harness.store.settle()
        #expect(cli.calls.count == 1)
    }

    // MARK: pi's file

    @Test func theLaunchEnvironmentIsTheKeychainValuesTheFileRefersTo() throws {
        let secrets = InMemorySecretStore(["secret/postgres/DATABASE_URI": "postgres://db"])
        let harness = try MCPFixtures.harness(secrets: secrets)
        let environment = harness.store.launchEnvironment()
        #expect(environment["SHEPHERD_MCP_SECRET_POSTGRES_DATABASE_URI"] == "postgres://db")
        #expect(environment["SHEPHERD_MCP_SECRET_GRAFANA_GRAFANA_SERVICE_ACCOUNT_TOKEN"] == nil, "a value that isn't in Keychain is not set")
        #expect(Set((environment[PiHome.mcpSecretNamesKey] ?? "").split(separator: " ").map(String.init)) == [
            "SHEPHERD_MCP_SECRET_POSTGRES_DATABASE_URI", "SHEPHERD_MCP_SECRET_GRAFANA_GRAFANA_SERVICE_ACCOUNT_TOKEN",
        ], "a name is listed even while its value is missing, so the model's shell never sees it either")
        #expect(!harness.written.isEmpty)
    }

    @Test func anEditReachesTheNextLaunch() throws {
        let harness = try MCPFixtures.harness()
        _ = harness.store.launchEnvironment()
        harness.store.setExposure("linear", .direct)
        _ = harness.store.launchEnvironment()
        let text = String(decoding: try #require(harness.written.last), as: UTF8.self)
        #expect(text.contains("\"direct\""))
    }

    /// Running threads watch pi's file, not the user's.
    @Test func switchingOffOrTakingAToolAwayRewritesPisFile() async throws {
        let cli = FakeMCPCLI()
        let harness = try MCPFixtures.harness(#"{"mcpServers": {"db": {"command": "db-mcp"}}}"#, cli: cli)
        func written() throws -> String { String(decoding: try #require(harness.written.last), as: UTF8.self) }
        harness.store.setTools("db", ["read"])
        await harness.store.settle()
        let chosen = try written()
        #expect(chosen.contains("\"hidden\"") && chosen.contains("\"read\""))
        harness.store.setTools("db", nil)
        harness.store.setExposure("db", .direct)
        await harness.store.settle()
        #expect(try written().contains("\"direct\""))
        harness.store.setEnabled("db", false)
        await harness.store.settle()
        #expect(try written().contains("\"enabled\": false"), "the last server off")
        #expect(cli.calls.isEmpty)
    }

    @Test func checkingAgainWithEveryServerOffStillWritesPisFile() async throws {
        let harness = try MCPFixtures.harness(#"{"mcpServers": {"db": {"command": "db-mcp", "shepherd": {"enabled": false}}}}"#)
        harness.store.refresh()
        await harness.store.settle()
        #expect(harness.written.count == 1)
    }

    /// The app and the host are two processes with a store each over one file and Keychain.
    @Test func aTokenReplacedByAnotherStoreReachesTheNextLaunch() throws {
        let secrets = InMemorySecretStore(["secret/db/T": "old"])
        let host = try MCPFixtures.harness(#"{"mcpServers": {"db": {"command": "db-mcp", "env": {"T": "${keychain:db/T}"}}}}"#, secrets: secrets)
        #expect(host.store.launchEnvironment()["SHEPHERD_MCP_SECRET_DB_T"] == "old")
        try secrets.set("new", for: "secret/db/T")
        #expect(host.store.launchEnvironment()["SHEPHERD_MCP_SECRET_DB_T"] == "new")
    }

    /// Other fleet Macs hold the item under the reference the file already has.
    @Test func aRenameKeepsItsReferencesAndTheOldNamesNextSecretIsKeptApart() throws {
        let secrets = InMemorySecretStore(["secret/github/TOKEN": "mine"])
        let store = try MCPFixtures.store(#"{"mcpServers": {"github": {"command": "gh-mcp", "env": {"TOKEN": "${keychain:github/TOKEN}"}}}}"#,
                                          secrets: secrets)
        var renamed = try #require(store.entry("github"))
        renamed.name = "github-work"
        try store.save(renamed, replacing: "github")
        #expect(store.entry("github-work")?.env["TOKEN"] == "${keychain:github/TOKEN}")
        #expect(secrets.value(for: "secret/github/TOKEN") == "mine")

        let added = MCPServerEntry.local("github", command: "gh-mcp", env: ["TOKEN": "${keychain:github/TOKEN}"])
        try store.save(added, secrets: ["TOKEN": "new"])
        #expect(store.entry("github")?.env["TOKEN"] == "${keychain:github/TOKEN_2}")
        try store.save(added, secrets: ["TOKEN": "newer"], replacing: "github")
        #expect(secrets.value(for: "secret/github/TOKEN_2") == "newer")
        try store.importEntries([.local("github", command: "gh-mcp", env: ["TOKEN": "imported"])], replace: true)
        #expect(store.entry("github")?.env["TOKEN"] == "${keychain:github/TOKEN_2}")
        #expect(secrets.value(for: "secret/github/TOKEN_2") == "imported")
        #expect(secrets.value(for: "secret/github/TOKEN") == "mine")

        store.remove("github-work")
        #expect(secrets.value(for: "secret/github/TOKEN") == nil)
        #expect(secrets.value(for: "secret/github/TOKEN_2") == "imported")
    }

    @Test func removingAServerKeepsWhatAnotherRefersTo() throws {
        let secrets = InMemorySecretStore(["secret/github/OWN": "mine", "secret/github/SHARED": "both"])
        let store = try MCPFixtures.store(#"""
        {"mcpServers": {"github": {"command": "gh-mcp", "env": {"O": "${keychain:github/OWN}", "S": "${keychain:github/SHARED}"}},
                        "other": {"command": "x", "env": {"S": "${keychain:github/SHARED}"}}}}
        """#, secrets: secrets)
        store.remove("github")
        #expect(secrets.value(for: "secret/github/OWN") == nil)
        #expect(secrets.value(for: "secret/github/SHARED") == "both")
    }

    // MARK: Sign-in

    @Test func signingInRunsPisLoginAndTellsItsOutputAsTheSheetsSteps() async throws {
        let cli = FakeMCPCLI()
        cli.reply = { arguments in
            if arguments.first == "login" {
                return (["Sign in to MCP server \"notion\" in your browser:", "https://mcp.notion.com/authorize?x=1"],
                        MCPCLIResult(status: 0, stdout: "Sign in to MCP server \"notion\" in your browser:\nhttps://mcp.notion.com/authorize?x=1\nSigned in to MCP server \"notion\" (14 tools).\n", stderr: ""))
            }
            return ([], FakeMCPCLI.list([(name: "notion", state: "connected", tools: Array(repeating: "t", count: 14), error: nil)]))
        }
        let harness = try MCPFixtures.harness(cli: cli)
        harness.store.beginSignIn("notion")
        let flow = try #require(harness.store.signIn)
        await flow.completion()
        #expect(flow.succeeded)
        #expect(cli.calls.first?.arguments == ["login", "notion", "--timeout", "300"])
        #expect(flow.model.phase == .done)
        #expect(flow.model.steps.map(\.state) == [.done, .done, .done])
        #expect(flow.model.subtitle == "notion is connected: 14 tools.")
        #expect(flow.authorizationURL?.absoluteString == "https://mcp.notion.com/authorize?x=1")
        flow.openBrowserAgain()
        #expect(harness.opened.map(\.absoluteString) == ["https://mcp.notion.com/authorize?x=1"])
        await harness.store.settle()
        #expect(cli.calls.map(\.arguments.first) == ["login", "list"], "the page asks pi again once signed in")
    }

    @Test func aSignInPiGivesUpOnShowsWhyAndSavesNothing() async throws {
        let cli = FakeMCPCLI()
        cli.reply = { _ in (["Sign in to MCP server \"notion\" in your browser:", "https://mcp.notion.com/authorize"],
                            MCPCLIResult(status: 1, stdout: "", stderr: "Sign-in to MCP server \"notion\" was cancelled or not completed within 300 seconds.")) }
        let harness = try MCPFixtures.harness(cli: cli)
        harness.store.beginSignIn("notion")
        let flow = try #require(harness.store.signIn)
        await flow.completion()
        #expect(flow.model.phase == .failed)
        #expect(flow.model.steps.map(\.state) == [.done, .done, .failed])
        #expect(flow.model.steps.last?.title == "Signing in didn’t finish")
        #expect(flow.model.subtitle == "Nothing was saved.")
        #expect(flow.model.details?.contains("not completed within 300 seconds") == true)
        #expect(!flow.succeeded)
    }

    @Test func closingTheSheetEndsPisLoginAndClosingItTwiceIsFine() async throws {
        let cli = FakeMCPCLI()
        cli.blocksLogin = true
        cli.reply = { _ in (["https://mcp.notion.com/authorize"], MCPCLIResult(status: 0, stdout: "", stderr: "")) }
        let harness = try MCPFixtures.harness(cli: cli)
        harness.store.beginSignIn("notion")
        let flow = try #require(harness.store.signIn)
        let state = harness.state
        try await bounded("the fake login to block") { await state.loginEntered.wait() }
        harness.store.closeSignIn()
        harness.store.closeSignIn()
        #expect(harness.store.signIn == nil)
        try await bounded("cancellation to reach the fake login") { await state.loginCancelled.wait() }
        await flow.completion()
        #expect(flow.authorizationURL?.absoluteString == "https://mcp.notion.com/authorize")
        #expect(!flow.succeeded, "a cancelled login never reads as signed in")
    }

    @Test func signingOutRunsPisLogoutAndAsksAgain() async throws {
        let cli = FakeMCPCLI()
        cli.reply = { _ in ([], FakeMCPCLI.list([(name: "linear", state: "needs-auth", tools: [], error: nil)])) }
        let harness = try MCPFixtures.harness(cli: cli)
        harness.store.signOut("linear")
        let state = harness.state
        try await bounded("sign-out to run logout, then list again") {
            if cli.calls.count >= 2 { return }
            for await _ in state.callNotifications {
                if cli.calls.count >= 2 { return }
            }
        }
        await harness.store.settle()
        #expect(cli.calls.map(\.arguments).prefix(2) == [["logout", "linear"], ["list", "--json"]])
        #expect(try row(harness.store, "linear").signIn == .signIn)
    }

    private func missingEngineHome() throws -> PiHome {
        let root = try makeScratchDirectory()
        let home = PiHome(directory: root.appendingPathComponent("pi"), engine: .missing(app: root), userHome: root.path)
        try home.installMCPConfig(Data(#"""
        {"mcpServers": {
          "my-docs": {"url":"https://docs.example/mcp","oauth":{"clientId":"client","clientSecret":"${SHEPHERD_MCP_SECRET_DOCS}"}},
          "header": {"url":"https://header.example/mcp","headers":{"Authorization":"Bearer fake"}}
        }}
        """#.utf8))
        return home
    }

    @Test(arguments: [true, false])
    func withoutPiLoginForwardsTheURLButOpensOnlyLocalRequests(quiet: Bool) async throws {
        let home = try missingEngineHome()
        let browser = MCPHarnessState(), lines = MCPHarnessState()
        let address = try #require(URL(string: "https://docs.example/oauth"))
        let runner = PiMCPCLI(home: home, openURL: { browser.open($0) }, login: { signIn, directory, timeout, send in
            #expect(signIn.name == "my-docs")
            #expect(signIn.url == "https://docs.example/mcp")
            #expect(signIn.oauth?.contains("${SHEPHERD_MCP_SECRET_DOCS}") == true)
            #expect(signIn.environment == ["SHEPHERD_MCP_SECRET_DOCS": "fixture"])
            #expect(directory == home.directory)
            #expect(timeout == 300)
            send(address)
        })
        let arguments = ["login", "my-docs", "--timeout", "300"] + (quiet ? [PiMCPCLI.noBrowser] : [])
        let result = await runner.run(arguments, environment: ["SHEPHERD_MCP_SECRET_DOCS": "fixture", "OTHER": "unused"], timeout: 310) {
            if let url = URL(string: $0) { lines.open(url) }
        }
        #expect(result.status == 0)
        #expect(lines.opened == [address])
        #expect(browser.opened == (quiet ? [] : [address]))
        #expect(result.stdout.isEmpty)
    }

    @Test func withoutPiLoginCancellationReachesOAuthAndDropsLateURLs() async throws {
        let home = try missingEngineHome()
        let state = MCPHarnessState()
        let runner = PiMCPCLI(home: home, openURL: { state.open($0) }, login: { _, _, _, send in
            state.loginEntered.open()
            await state.loginGate.wait()
            #expect(Task.isCancelled)
            send(URL(string: "https://docs.example/late")!)
        })
        let task = Task { await runner.run(["login", "my-docs"], environment: [:], timeout: 10) { _ in Issue.record("Late link") } }
        defer { task.cancel() }
        try await bounded("native login to start") { await state.loginEntered.wait() }
        task.cancel()
        #expect(await task.value.status != 0)
        #expect(state.opened.isEmpty)
    }

    @Test func withoutPiOAuthRefusesHeaderAuthenticationAndSignsOutOnlyTheRequestedServer() async throws {
        let home = try missingEngineHome()
        let runner = PiMCPCLI(home: home, login: { _, _, _, _ in Issue.record("Must not start OAuth") })
        let result = await runner.run(["login", "header"], environment: [:], timeout: 10, onLine: nil)
        #expect(result.status != 0)
        let auth = home.directory.appendingPathComponent("mcp-auth.json")
        let fixture = Data(#"{"mcp__my_docs|https://docs.example/mcp":{},"mcp__other|https://other.example/mcp":{}}"#.utf8)
        for removed in [false, true] {
            try fixture.write(to: auth)
            let logout: MCPCLIResult
            if removed {
                try home.installMCPConfig(Data("{}".utf8))
                logout = await runner.logoutRemoved("my-docs", url: "https://docs.example/mcp", environment: [:])
            } else {
                logout = await runner.run(["logout", "my-docs"], environment: [:], timeout: 15, onLine: nil)
            }
            #expect(logout.status == 0)
            let remaining = try Data(contentsOf: auth)
            #expect(!MCPPiAuth.hasCredentials(server: "my-docs", url: "https://docs.example/mcp", in: remaining))
            #expect(MCPPiAuth.hasCredentials(server: "other", url: "https://other.example/mcp", in: remaining))
        }
    }

    @Test func pisOutputIsReadDefensively() {
        #expect(MCPPiReport.parse("not json") == nil)
        #expect(MCPPiReport.parse(#"{"servers": [{"name": "a"}, {"nope": 1}], "errors": ["x: server \"b\": legacy SSE"]}"#)
            == MCPPiReport(servers: [.init(name: "a", enabled: true, state: "failed", tools: [], error: nil)], errors: ["x: server \"b\": legacy SSE"]))
        let report = MCPPiReport(servers: [], errors: ["/h/mcp.json: server \"b\": legacy SSE transport is not supported", "plain error"])
        #expect(report.configProblems == ["b": "legacy SSE transport is not supported"])
        #expect(MCPPiAuth.hasCredentials(server: "my-server", url: "https://x/mcp", in: Data(#"{"mcp__my_server|https://x/mcp": {}}"#.utf8)))
        #expect(!MCPPiAuth.hasCredentials(server: "a", url: "https://x/mcp", in: Data("[]".utf8)))
        #expect(!MCPPiAuth.hasCredentials(server: "a", url: "https://x/mcp", in: nil))
    }

    // MARK: Editing

    /// A secret typed in the sheet goes to Keychain; the file only ever holds its reference.
    @Test func secretsAreNeverWrittenAsPlaintext() throws {
        let secrets = InMemorySecretStore()
        let store = try MCPFixtures.store(nil, secrets: secrets)
        var entry = MCPServerEntry.local("grafana", command: "mcp-grafana", env: ["GRAFANA_URL": "https://g"])
        entry.env["GRAFANA_SERVICE_ACCOUNT_TOKEN"] = MCPSecretReference.reference(server: "grafana", name: "GRAFANA_SERVICE_ACCOUNT_TOKEN")
        try store.save(entry, secrets: ["GRAFANA_SERVICE_ACCOUNT_TOKEN": "glsa_topsecret"])
        let imported = MCPServerEntry.remote("api", url: "https://api.x/mcp", headers: ["Authorization": "Bearer sk-live-123"])
        try store.importEntries([imported], replace: false)
        let text = try String(contentsOf: store.dependencies.file.url, encoding: .utf8)
        #expect(!text.contains("glsa_topsecret") && !text.contains("sk-live-123"))
        #expect(text.contains("${keychain:grafana/GRAFANA_SERVICE_ACCOUNT_TOKEN}"))
        #expect(text.contains("Bearer ${keychain:api/Authorization}"))
        #expect(secrets.value(for: "secret/grafana/GRAFANA_SERVICE_ACCOUNT_TOKEN") == "glsa_topsecret")
        #expect(secrets.value(for: "secret/api/Authorization") == "sk-live-123")
        // Copy JSON hands out the references, never the values.
        #expect(store.json(for: "api")?.contains("${keychain:api/Authorization}") == true)
    }

    @Test func removingAServerDeletesItsKeychainItemsAndPisSignIn() async throws {
        let secrets = InMemorySecretStore(["secret/postgres/DATABASE_URI": "x", "oauth/postgres": "{}", "secret/grafana/T": "y"])
        let harness = try MCPFixtures.harness(secrets: secrets)
        harness.store.remove("postgres")
        #expect(harness.store.entry("postgres") == nil)
        #expect(secrets.accounts(withPrefix: "") == ["secret/grafana/T"])
        let state = harness.state
        let cli = harness.cli
        try await bounded("pi's logout to run for the removed server") {
            if cli.calls.contains(where: { $0.arguments == ["logout", "postgres"] }) { return }
            for await _ in state.callNotifications {
                if cli.calls.contains(where: { $0.arguments == ["logout", "postgres"] }) { return }
            }
        }
    }

    @Test func settingsEditsReachTheFile() throws {
        let store = try MCPFixtures.store()
        store.setExposure("linear", .direct)
        store.setTools("linear", ["create_issue"])
        guard case .document(let document) = store.dependencies.file.read() else { Issue.record("unreadable"); return }
        let settings = try #require(document.server("linear")).settings
        #expect(settings.exposure == .direct && settings.tools == ["create_issue"])
    }

    @Test func anInvalidFileDisablesEditing() throws {
        let store = try MCPFixtures.store("{ nope")
        #expect(!store.isEditable)
        #expect(store.invalidMessage == "mcp.json isn’t valid JSON (line 1)")
        store.setEnabled("linear", false)
        #expect(try String(contentsOf: store.dependencies.file.url, encoding: .utf8) == "{ nope")
    }

    @Test func setupAddRefusesANameThatAppearedAndDoesNotWriteItsSecret() throws {
        let secrets = InMemorySecretStore()
        let store = try MCPFixtures.store(secrets: secrets)
        #expect(throws: MCPConfigError.serverExists("linear")) {
            try store.save(.remote("linear", url: "https://other.example/mcp"), secrets: ["Authorization": "token"], onlyIfAbsent: true)
        }
        #expect(secrets.accounts(withPrefix: "secret/linear/").isEmpty)
        #expect(store.entry("linear")?.url == "https://mcp.linear.app/mcp")
    }

    @Test func setupAddRefusesANameThatAliasesAnExistingToolPrefix() throws {
        let store = try MCPFixtures.store(#"{"mcpServers":{"fixture-server":{"command":"fixture"}}}"#)
        #expect(throws: MCPConfigError.serverExists("fixture_server")) {
            try store.save(.local("fixture_server", command: "other"), onlyIfAbsent: true)
        }
        #expect(store.entry("fixture-server") != nil && store.entry("fixture_server") == nil)
    }

    @Test func setupReviewAcceptsOnlyItsFirstDecision() {
        var answers = [AppRelayResult]()
        let review = MCPSetupReviewResponse(answer: { answers.append($0) })
        review.respond(.dismissed)
        review.respond(.saved)
        #expect(answers == [.mcpSetup(outcome: .dismissed)])
    }

    @Test func setupReviewDisclosesNormalizedCrossScopeOverrides() {
        let global = [MCPServerEntry.local("linear-server", command: "global-mcp")]
        let own = [MCPServerEntry.local("shop_mcp", command: "space-mcp")]
        let inherited = [MCPServerEntry.local("notion", command: "parent-mcp")]

        let globalNotice = MCPSetupReviewPresentation.scopeNotice(
            scope: .global, name: "shop-mcp", globalEntries: global, spaceEntries: own,
            inheritedEntries: inherited, parentName: "Parent")
        #expect(globalNotice?.contains("owning space’s shop_mcp server takes precedence") == true)

        let spaceNotice = MCPSetupReviewPresentation.scopeNotice(
            scope: .space(SpaceID(rawValue: "shop"), name: "Shop"), name: "linear_server",
            globalEntries: global, spaceEntries: own, inheritedEntries: inherited, parentName: "Parent")
        #expect(spaceNotice == "Saving linear_server in this space overrides global linear-server.")

        let inheritedNotice = MCPSetupReviewPresentation.scopeNotice(
            scope: .space(SpaceID(rawValue: "shop"), name: "Shop"), name: "notion",
            globalEntries: [], spaceEntries: own, inheritedEntries: inherited, parentName: "Parent")
        #expect(inheritedNotice == "Saving notion in this space overrides inherited notion from Parent.")
    }

    // MARK: Import

    @Test(arguments: [
        (#"{"mcpServers": {"a": {"command": "x"}, "b": {"url": "https://b/mcp"}}}"#, ["a", "b"]),
        (#"{"servers": {"gh": {"type": "http", "url": "https://api.githubcopilot.com/mcp/"}}}"#, ["gh"]),
        (#"{"linear": {"url": "https://mcp.linear.app/mcp"}}"#, ["linear"]),
        (#""linear": {"url": "https://mcp.linear.app/mcp"},"#, ["linear"]),
    ])
    func importReadsEveryShape(text: String, names: [String]) throws {
        #expect(try MCPImport.parse(text).get().map(\.name) == names)
    }

    @Test func importRefusesWhatIsntServers() {
        #expect(MCPImport.parse(#"{"theme": "dark"}"#) == .failure(.noServers))
        #expect(MCPImport.parse("{\n\"a\": }") == .failure(.invalid(line: 2)))
    }

    @Test func importSkipsOrReplacesClashes() throws {
        let store = try MCPFixtures.store()
        let incoming = [MCPServerEntry.remote("linear", url: "https://other/mcp"), .local("new", command: "x")]
        #expect(store.clashes(incoming) == ["linear"])
        #expect(try store.importEntries(incoming, replace: false) == 1)
        #expect(store.entry("linear")?.url == "https://mcp.linear.app/mcp")
        #expect(try store.importEntries(incoming, replace: true) == 2)
        #expect(store.entry("linear")?.url == "https://other/mcp")
    }

    // MARK: Names

    @Test(arguments: [
        ("https://mcp.notion.com/mcp", "notion"), ("https://mcp.linear.app/mcp", "linear"),
        ("https://api.githubcopilot.com/mcp/", "github"), ("https://mcp.sentry.dev/mcp", "sentry"),
    ])
    func aURLSuggestsItsServersName(url: String, name: String) throws {
        #expect(MCPServerName.suggested(for: try #require(URL(string: url))) == name)
    }

    @Test(arguments: [
        (["npx", "@playwright/mcp@latest"], "playwright"), (["mcp-grafana", "--disable-write"], "grafana"),
        (["uvx", "postgres-mcp", "--access-mode=restricted"], "postgres"),
        (["npx", "-y", "@modelcontextprotocol/server-filesystem", "/tmp"], "modelcontextprotocol"),
    ])
    func aCommandSuggestsItsServersName(command: [String], name: String) {
        #expect(MCPServerName.suggested(forCommand: command) == name)
    }

    @Test(arguments: [("my-server", "mcp__my_server", true), ("My_Server2", "mcp__My_Server2", true), ("a.b", "mcp__a.b", false), ("", "mcp__", false), ("é", "mcp__é", false)])
    func aServerNameIsPisAndPrefixesItsTools(name: String, prefix: String, valid: Bool) {
        #expect(MCPServerName.toolPrefix(name) == prefix)
        #expect(MCPServerName.isValid(name) == valid)
    }
}
