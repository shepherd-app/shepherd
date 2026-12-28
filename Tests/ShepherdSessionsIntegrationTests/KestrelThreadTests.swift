import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

/// A thread on Kestrel (Settings ▸ Harnesses), run for real: the real `SessionServer` starts
/// Kestrel's RPC server (`shepherd-kestrel-engine`, the server the app serves from its own executable) against the
/// scripted provider the pi engine's thread tests use (`Tests/Extensions/engine-provider.mjs`), so every record the
/// thread reads is one Kestrel wrote. Needs the staged engine's node for that provider, as CI stages it.
@Suite("A thread on Kestrel", .integrationTimeLimit,
       .enabled(if: StagedPiEngine.found != nil, "stage the engine: python3 scripts/pi_engine.py stage"))
struct KestrelThreadTests {
    @Test func launchUsesOnlyTheOwningHostsGlobalAndRepositoryAgentsFiles() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let store = kestrel.host.server.instructions
        _ = try store.save(.agents, content: "Shared host rule.")
        _ = try store.save(.appendSystem, content: "Pi-only rule.")
        try FileManager.default.createDirectory(at: kestrel.project.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try "Repository rule.".write(to: kestrel.project.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
        let thread = try await kestrel.startThread()
        _ = try await thread.ready()
        let url = try #require(KestrelSessionFile.promptURL(sessionID: thread.agent.effectivePiSessionID, home: kestrel.engine.home))
        let prompt = try String(contentsOf: url, encoding: .utf8)
        #expect(prompt.contains("Shared host rule."))
        #expect(prompt.contains("Repository rule."))
        #expect(!prompt.contains("Pi-only rule."))
    }

    @Test func aThreadStartedOnAKestrelModelRunsItsTurnsOnKestrel() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let thread = try await kestrel.startThread()
        #expect(thread.agent.engine == .kestrel)
        let ready = try await thread.ready()
        #expect(ready.model == "fixture/fixture", "the model reads as the catalog names it")

        _ = try await thread.send("hello", from: ready)
        var settled = try await thread.settled("the reply") { $0.messages.last?.blocks.last?.text == "ok" }
        // With no status extension, the sidebar's Done comes from the engine's own settle.
        try await eventually("the thread to read as done") { kestrel.host.server.state.agents.first { $0.id == thread.agent.id }?.status == .done }
        #expect(settled.messages.map(\.role) == ["user", "assistant"])
        #expect(settled.stats?.contextTokens == 100, "the context the provider reported")

        _ = try await thread.send("think about it", from: settled)
        settled = try await thread.settled("the reasoned reply") { $0.messages.last?.blocks.last?.text == "thought about it" }
        #expect(settled.messages.last?.blocks.map(\.kind) == [.thinking, .text])
        #expect(settled.messages.last?.blocks.first?.text == "weighing it")

        // The scripted provider calls pi's `bash`, which Kestrel has no tool by that name for: the call still gets
        // its row and a result, and the run goes on to its answer.
        _ = try await thread.send("tool run", from: settled)
        settled = try await thread.settled("the reply after a tool call") { $0.messages.last?.blocks.last?.text == "tool done" }
        #expect(settled.messages.suffix(4).map(\.role) == ["user", "assistant", "toolResult", "assistant"])
        #expect(settled.messages.suffix(2).first?.toolCallID == "call_1")
    }

    /// Shepherd's own tools reach a Kestrel thread over its RPC channel, and the host answers them as it answers pi's, as the
    /// thread's agent under the peer check the app runs: no tool server process, and no other process speaking for it.
    @Test func shepherdsToolsAnswerFromTheHost() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        kestrel.host.useRealPeerCheck()
        let notified = Notified()
        kestrel.host.server.onNotify = { _, title, body in notified.add("\(title): \(body)") }
        let thread = try await kestrel.startThread()
        _ = try await thread.send(#"call terminal_list {}"#, from: try await thread.ready())
        var settled = try await thread.settled("the list") { $0.messages.last?.role == "assistant" && $0.messages.last?.blocks.last?.text.isEmpty == false && $0.messages.count >= 4 }
        // This host has no terminals to control, and says so: the question reached it.
        #expect(settled.messages.last?.blocks.last?.text.contains("terminal control unavailable") == true)

        _ = try await thread.send(#"call notify {"title":"Build finished","body":"All green"}"#, from: settled)
        settled = try await thread.settled("the notification's answer") { $0.messages.last?.blocks.last?.text == "notified: Build finished" }
        try await eventually("the host notified") { notified.all == ["Build finished: All green"] }

        // The browser has its own authenticated channel. This isolated host has no window.
        _ = try await thread.send("call browser_tabs {}", from: settled)
        let browser = try await thread.settled("the browser response") { $0.messages.count >= 12 && $0.messages.last?.role == "assistant" }
        #expect(browser.messages.last?.blocks.last?.text.contains("browser needs Shepherd's window") == true)
    }

    /// Another thread's message (agent_send, a Fleet result) reaches a Kestrel thread that has called no tool yet: the host's
    /// channel for it is open from its start and takes the message, so the host gives it to the thread as its next message.
    @Test func anotherThreadsMessageReachesAKestrelThread() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        kestrel.host.useRealPeerCheck()
        let receiver = try await kestrel.startThread()
        let idle = try await receiver.ready()
        let framed = AgentMessageFraming.framed(from: "Release", "rerun the tests")
        try await eventually("the thread's channel to take the message") {
            await kestrel.host.server.pushMessage(toAgent: receiver.agent.id, text: framed, delivery: .task)
        }
        let got = try await receiver.settled("the message and its reply") { $0.messages.count >= idle.messages.count + 2 && $0.messages.last?.blocks.last?.text == "ok" }
        #expect(got.messages.filter { $0.role == "user" }.map { $0.blocks.first?.text } == [framed], "delivered once")
    }

    /// Another thread's report (`delivery: report`) is context a Kestrel thread reads without a turn, as pi's is: one sent
    /// while it is idle and one sent while it works both reach the model, neither starts a turn nor shows in the thread.
    @Test func aReportReachesAKestrelThreadAsContextWithoutATurn() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        kestrel.host.useRealPeerCheck()
        let thread = try await kestrel.startThread()
        let idle = try await thread.ready()
        let first = AgentMessageFraming.framed(from: "Release", "tests are green")
        try await eventually("the idle thread to take the report") {
            await kestrel.host.server.pushMessage(toAgent: thread.agent.id, text: first, delivery: .report)
        }
        _ = try await thread.send("slow please", from: idle)
        _ = try await thread.snapshot("the reply streaming") { $0.running }
        let second = AgentMessageFraming.framed(from: "Release", "the build is signed")
        #expect(await kestrel.host.server.pushMessage(toAgent: thread.agent.id, text: second, delivery: .report))
        let slow = try await thread.settled("the slow reply") { $0.messages.last?.blocks.first?.text.contains("word59") == true }

        _ = try await thread.send("recall", from: slow)
        let recalled = try await thread.settled("the recall") { $0.messages.last?.blocks.last?.text.hasPrefix("read:") == true }
        #expect(recalled.messages.last?.blocks.last?.text == "read: \(first) | slow please | \(second)",
                "\(recalled.messages.map { $0.blocks.map(\.text) })")
        #expect(recalled.messages.map(\.role) == ["user", "assistant", "user", "assistant"], "the reports show nothing and start no turn")
    }

    /// Another thread's live requests reach a Kestrel thread as they reach pi's: agent_read reads its history, agent_wait
    /// sees it idle, agent_interrupt stops its run, and agent_steer gives it a message, which starts it when idle.
    @Test func liveRequestsFromAnotherThreadReachAKestrelThread() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        kestrel.host.useRealPeerCheck()
        let target = try await kestrel.startThread()
        let id = target.agent.id.rawValue
        _ = try await target.send("hello", from: try await target.ready())
        var seen = try await target.settled("its reply") { $0.messages.last?.blocks.last?.text == "ok" }
        let caller = try await kestrel.startThread()
        var asked = try await caller.ready()
        func ask(_ call: String) async throws -> String {
            let before = asked.messages.count
            _ = try await caller.send(call, from: asked)
            asked = try await caller.settled(call) { $0.messages.count >= before + 4 && $0.messages.last?.role == "assistant" }
            return asked.messages.last?.blocks.last?.text ?? ""
        }

        let read = try await ask(#"call agent_read {"agentID":"\#(id)","limit":5}"#)
        let page = try #require(try JSONSerialization.jsonObject(with: Data(read.utf8)) as? [String: Any], "\(read)")
        let rows = try #require(page["messages"] as? [[String: Any]])
        #expect(rows.map { $0["role"] as? String } == ["user", "assistant"] && rows.map { $0["text"] as? String } == ["hello", "ok"], "\(rows)")
        #expect(page["nextCursor"] as? String == seen.messages.last?.entryID)

        #expect(try await ask(#"call agent_wait {"agentID":"\#(id)","timeoutSeconds":5}"#).hasPrefix("current activity settled"))

        _ = try await target.send("slow please", from: seen)
        _ = try await target.snapshot("its run") { $0.running }
        #expect(try await ask(#"call agent_interrupt {"agentID":"\#(id)"}"#).hasPrefix("current-turn cancellation requested"))
        seen = try await target.settled("the stopped run") { $0.messages.last?.role == "assistant" && $0.messages.count == 4 }
        #expect(seen.messages.last?.status == "aborted")

        #expect(try await ask(#"call agent_steer {"agentID":"\#(id)","text":"check the logs"}"#).hasPrefix("steering dispatch requested"))
        let steered = try await target.settled("the steered turn") { $0.messages.count == 6 && $0.messages.last?.blocks.last?.text == "ok" }
        let message = try #require(steered.messages[4].blocks.first?.text)
        #expect(message.hasPrefix("[from:") && message.contains("check the logs"), "\(message)")
    }

    /// A tool that answers with a picture (computer use's, from a stand-in driver) reaches Kestrel as a picture: the model is
    /// sent it and the thread keeps it. The thread's driver is its own and ends with the thread.
    @Test func aToolsPictureReachesKestrelAsAPictureAndItsDriverEndsWithTheThread() async throws {
        let driver = try ComputerUseStandIn()
        let kestrel = try await KestrelHost.launch(environment: driver.environment)
        defer { kestrel.stop() }
        kestrel.host.useRealPeerCheck()
        let thread = try await kestrel.startThread()
        _ = try await thread.send(#"call zoom {"scale":2}"#, from: try await thread.ready())
        let settled = try await thread.settled("the zoom's answer") { $0.messages.last?.role == "assistant" && $0.messages.count >= 4 }
        #expect(settled.messages.last?.blocks.last?.text == "zoomed 2x [1 image]", "\(settled.messages.map { $0.blocks.map(\.text) })")
        let result = try #require(settled.messages.first { $0.role == "toolResult" })
        #expect(result.blocks.contains { $0.kind == .unsupportedImage }, "the thread keeps the picture with the result")

        let service = try #require(driver.servicePIDs.first, "the thread's driver started")
        #expect(kill(service, 0) == 0)
        try await kestrel.host.server.deleteAgent(thread.agent.id)
        try await eventually("the thread's driver ended with it") { kill(service, 0) != 0 }
    }

    /// Stop while a host tool waits: the call is cancelled on the host (its driver is told), the run ends at once rather than
    /// at a timeout, and the thread takes the next message.
    @Test func stoppingARunDuringASlowHostToolDoesNotHang() async throws {
        let driver = try ComputerUseStandIn()
        let kestrel = try await KestrelHost.launch(environment: driver.environment)
        defer { kestrel.stop() }
        let thread = try await kestrel.startThread()
        _ = try await thread.send(#"call click {"x":1,"y":2}"#, from: try await thread.ready())
        try await eventually("the click to reach the driver") { driver.log.contains("call click") }
        let running = try await thread.snapshot("the call running") { $0.running }
        let clock = ContinuousClock(), stopped = clock.now
        let stop = try await thread.request(.abort(expectedSessionID: running.piSessionID, generation: running.generation, operationID: UUID()))
        #expect(stop.failureCode == nil)
        let after = try await thread.settled("the stopped run") { $0.messages.contains { $0.role == "toolResult" } }
        #expect(clock.now - stopped < .seconds(20), "the run ended at the Stop, not at a timeout")
        try await eventually("the driver told the call is cancelled") { driver.log.contains("cancelled") }

        _ = try await thread.send("hello", from: after)
        let next = try await thread.settled("the next reply") { $0.messages.last?.blocks.last?.text == "ok" }
        #expect(next.messages.filter { $0.role == "user" }.count == 2)
    }

    /// The space's prompt templates and skills are a Kestrel thread's slash commands, and a ported tool answers from the host.
    @Test func theSpacesCommandsAndTheOtherThreadToolsWork() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let prompts = kestrel.project.appendingPathComponent(".shepherd/prompts", isDirectory: true)
        let skill = kestrel.project.appendingPathComponent(".shepherd/skills/release", isDirectory: true)
        try FileManager.default.createDirectory(at: prompts, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: skill, withIntermediateDirectories: true)
        try "---\ndescription: Say a word\nargument-hint: <word>\n---\ncall agent_list {\"details\":$1}\n".write(to: prompts.appendingPathComponent("peers.md"), atomically: true, encoding: .utf8)
        try "---\nname: release\ndescription: Ship it\n---\nRun the checks.\n".write(to: skill.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)

        let thread = try await kestrel.startThread()
        let ready = try await thread.snapshot("its commands") { $0.commands?.contains { $0.name == "peers" } == true }
        let commands = ready.commands ?? []
        #expect(commands.first { $0.name == "peers" }?.arguments == "<word>")
        #expect(commands.contains { $0.name == "skill:release" })
        #expect(commands.contains { $0.name == "skill:shepherd" }, "the skill on working in Shepherd comes with its tools")

        // The template becomes the message the model reads, which here asks for a tool by name.
        _ = try await thread.send("/peers false", from: ready)
        let settled = try await thread.settled("the list") { $0.messages.last?.role == "assistant" && $0.messages.count >= 4 && $0.messages.last?.blocks.last?.text.isEmpty == false }
        // This test host serves no other threads, and says so: the ported tool's question reached it.
        #expect(settled.messages.last?.blocks.last?.text.contains("agent peers unavailable") == true, "\(settled.messages.map { $0.blocks.map(\.text) })")
    }

    /// Settings ▸ Tools ▸ MCP servers reach a Kestrel thread as they reach pi's: a stdio server from the user's file, with a
    /// Keychain value in its environment, answers the thread's call. The value travels in Kestrel's environment, never its
    /// command line.
    @Test func aServerFromSettingsAnswersWithItsKeychainValueKeptOffTheCommandLine() async throws {
        let scratch = try makeScratchDirectory("kestrel-mcp")
        let pi = PiSetup(engine: PiSetup.app.engine, home: scratch.appendingPathComponent("pi"), userHome: scratch.path)
        try FileManager.default.createDirectory(at: pi.home, withIntermediateDirectories: true)
        let stub = scratch.appendingPathComponent("vault-mcp.mjs")
        try Self.vaultServer.write(to: stub, atomically: true, encoding: .utf8)
        let node = try #require(StagedPiEngine.found).node.path
        // The user's file, and pi's file derived from it, as Settings writes them; the Keychain is the test's.
        guard case .document(let document) = MCPConfigFile.parse(Data(#"""
        {"mcpServers": {"vault": {"command": "\#(node)", "args": ["\#(stub.path)"], "env": {"VAULT_TOKEN": "${keychain:vault/TOKEN}"}}}}
        """#.utf8)) else { Issue.record("the fixture file does not parse"); return }
        let derived = MCPPiConfig.derive(document, home: scratch.path)
        try derived.json.write(to: pi.home.appendingPathComponent("mcp.json"))
        let secret = try #require(derived.secrets.first)
        let keychain = [secret.account: "kc-fixture-4417"]

        let kestrel = try await KestrelHost.launch(pi: pi)
        defer { kestrel.stop() }
        let mcp: AgentSpawn.MCP = { _, _, _, _, _ in
            MCPLaunch(extensions: MCPLaunch.builtIns, environment: [secret.variable: keychain[secret.account] ?? "",
                                                                    PiHome.mcpSecretNamesKey: secret.variable])
        }
        let id = try await kestrel.host.server.startNewAgent(kestrel.config(), launch: AgentLaunchSettings(), defaultServiceTier: .standard, mcp: mcp)
        let thread = try kestrel.thread(id)
        _ = try await thread.send("call mcp__vault__reveal {}", from: try await thread.ready())
        let settled = try await thread.settled("the server's answer") { $0.messages.last?.role == "assistant" && $0.messages.count >= 4 }
        #expect(settled.messages.last?.blocks.last?.text == "token=kc-fixture-4417 own-argv=clean kestrel-argv=clean",
                "\(settled.messages.map { $0.blocks.map(\.text) })")
    }

    /// A remote server Settings signed in to with OAuth reaches a Kestrel thread as it reaches pi's, from the same sign-in in
    /// pi's store: a token the server refuses is renewed with the stored refresh token (even without pi, written back where
    /// pi and Settings read it), at the start and again when it expires mid-thread; when the sign-in is gone the thread is
    /// told to sign in as pi's is, and Settings' store no longer holds it; a sign-in made since is used by the next call.
    @Test func aServerSignedInWithOAuthIsRenewedFromPisStoreAndAsksForASignInWhenItIsGone() async throws {
        let oauth = try OAuthStandIn()
        defer { oauth.stop() }
        let scratch = try makeScratchDirectory("kestrel-mcp-oauth")
        let pi = PiSetup(engine: .missing(app: scratch), home: scratch.appendingPathComponent("pi"), userHome: scratch.path)
        try FileManager.default.createDirectory(at: pi.home, withIntermediateDirectories: true)
        let url = "http://127.0.0.1:\(oauth.port)/mcp"
        guard case .document(let document) = MCPConfigFile.parse(Data(#"{"mcpServers": {"acme": {"url": "\#(url)"}}}"#.utf8)) else {
            Issue.record("the fixture file does not parse"); return
        }
        try MCPPiConfig.derive(document, home: scratch.path).json.write(to: pi.home.appendingPathComponent("mcp.json"))
        // The sign-in Settings made: its client, and a token the server no longer takes.
        let key = "mcp__acme|\(url)"
        let store = pi.home.appendingPathComponent("mcp-auth.json")
        func signIn(_ access: String, _ refresh: String) throws {
            let state: [String: Any] = [key: ["serverUrl": url, "clientInformation": ["client_id": "client-seed", "redirect_uris": ["http://127.0.0.1:1/callback"]],
                                              "tokens": ["access_token": access, "refresh_token": refresh, "token_type": "Bearer"]]]
            try JSONSerialization.data(withJSONObject: state).write(to: store)
        }
        func stored() -> String? {
            let states = (try? JSONSerialization.jsonObject(with: Data(contentsOf: store))) as? [String: Any]
            return ((states?[key] as? [String: Any])?["tokens"] as? [String: Any])?["access_token"] as? String
        }
        try oauth.post("/test/grant", "at-unused rt-seed read")
        try signIn("at-stale", "rt-seed")

        let kestrel = try await KestrelHost.launch(pi: pi)
        defer { kestrel.stop() }
        let mcp: AgentSpawn.MCP = { _, _, _, _, _ in MCPLaunch(extensions: MCPLaunch.builtIns, environment: [:]) }
        let id = try await kestrel.host.server.startNewAgent(kestrel.config(), launch: AgentLaunchSettings(), defaultServiceTier: .standard, mcp: mcp)
        let thread = try kestrel.thread(id)
        var seen = try await thread.ready()
        func call() async throws -> String {
            let before = seen.messages.count
            _ = try await thread.send("call mcp__acme__list_issues {}", from: seen)
            seen = try await thread.settled("the server's answer") { $0.messages.count >= before + 4 && $0.messages.last?.role == "assistant" }
            return seen.messages.last?.blocks.last?.text ?? ""
        }

        // Refused at the start, renewed, and answered; the renewed token is pi's, in pi's store.
        #expect(try await call() == "ISSUE-1 The login page loops", "\(seen.messages.map { $0.blocks.map(\.text) })")
        let renewed = try #require(stored())
        #expect(renewed != "at-stale" && renewed.hasPrefix("at-"))

        // The token expires mid-thread: renewed again with the refresh token pi stored.
        try oauth.post("/test/expire")
        #expect(try await call() == "ISSUE-1 The login page loops")
        #expect(stored() != renewed && stored() != nil)

        // The sign-in is gone: the thread is told to sign in, and the store Settings reads holds none.
        try oauth.post("/test/revoke")
        #expect(try await call() == "MCP server \"acme\" requires sign-in. Run /mcp to sign in.")
        #expect(stored() == nil)

        // Signed in again (as Settings' Sign in leaves pi's store): the next call uses it.
        try oauth.post("/test/grant", "at-fresh rt-fresh read")
        try signIn("at-fresh", "rt-fresh")
        #expect(try await call() == "ISSUE-1 The login page loops")
        let log = try oauth.log()
        #expect(log.contains { $0["path"] as? String == "/auth/token" && ($0["body"] as? String)?.contains("grant_type=refresh_token") == true })
        #expect(log.last { $0["path"] as? String == "/mcp" }?["authorization"] as? String == "Bearer at-fresh")
    }

    /// A space's server reaches a Kestrel thread as it reaches pi's whatever its settings: one hidden tool is not offered, a
    /// working folder that names a variable is expanded and the server starts there, and in a Goal loop step that may only
    /// read its tools are offered and a write is refused in the loop's words without reaching the server. A legacy SSE
    /// server is run by neither harness, and the others start without it.
    @Test func aSpacesServerKeepsItsHiddenToolsFolderAndALoopsReadOnlyStep() async throws {
        let scratch = try makeScratchDirectory("kestrel-mcp-scoped")
        let pi = PiSetup(engine: PiSetup.app.engine, home: scratch.appendingPathComponent("pi"), userHome: scratch.path)
        try FileManager.default.createDirectory(at: pi.home, withIntermediateDirectories: true)
        try Data(#"{"mcpServers": {}}"#.utf8).write(to: pi.home.appendingPathComponent("mcp.json"))
        let stub = scratch.appendingPathComponent("tracker-mcp.mjs"), calls = scratch.appendingPathComponent("calls.log")
        try Self.trackerServer.write(to: stub, atomically: true, encoding: .utf8)
        let node = try #require(StagedPiEngine.found).node.path

        let kestrel = try await KestrelHost.launch(pi: pi)
        defer { kestrel.stop() }
        let tools = kestrel.project.appendingPathComponent("tools", isDirectory: true)
        try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: kestrel.project.appendingPathComponent(".shepherd"), withIntermediateDirectories: true)
        try Data(#"""
        {"mcpServers": {
          "tracker": {"command": "\#(node)", "args": ["\#(stub.path)", "\#(calls.path)"], "cwd": "${TRACKER_HOME_UNSET:-tools}",
                      "exposure": "direct", "toolExposure": {"delete": "hidden"}},
          "feed": {"type": "sse", "url": "https://feed.example.com/sse"}}}
        """#.utf8).write(to: kestrel.project.appendingPathComponent(".shepherd/mcp.json"))
        // A loop's step that doesn't write: its scope, and no step of the loop's write steps.
        let scope = [LoopScopeExtension.environmentKey: #"{"servers":["tracker","feed"],"writes":{"steps":["build"]}}"#]
        let mcp: AgentSpawn.MCP = { _, _, _, _, _ in MCPLaunch(extensions: MCPLaunch.builtIns, environment: scope) }
        let id = try await kestrel.host.server.startNewAgent(kestrel.config(), launch: AgentLaunchSettings(), defaultServiceTier: .standard, mcp: mcp)
        let thread = try kestrel.thread(id)
        var seen = try await thread.ready()
        func call(_ tool: String) async throws -> String {
            let before = seen.messages.count
            _ = try await thread.send("call \(tool) {}", from: seen)
            seen = try await thread.settled(tool) { $0.messages.count >= before + 2 && $0.messages.last?.role == "assistant" }
            return seen.messages.last?.blocks.last?.text ?? ""
        }

        #expect(try await call("mcp__tracker__where") == PiHome.canonical(tools.path), "\(seen.messages.map { $0.blocks.map(\.text) })")
        #expect(try await call("mcp__tracker__post") == "mcp__tracker__post changes things outside Shepherd, and this loop runs its write tools "
                + "only in build (after Pick). Don't post, reply or update anything in this step: say in your report what should be done.")
        let hidden = try await call("mcp__tracker__delete")
        #expect(hidden.hasPrefix("Not offered:") && hidden.contains("mcp__tracker__where") && hidden.contains("mcp__tracker__post")
                && !hidden.contains("mcp__tracker__delete") && !hidden.contains("mcp__feed"), "\(hidden)")
        let reached = (try? String(contentsOf: calls, encoding: .utf8)) ?? ""
        #expect(reached.split(separator: "\n") == ["where"], "only the read reached the server: \(reached)")
    }

    /// A stdio MCP server with three tools: `where` (read-only: the folder it runs in), `post` and `delete`, each call logged.
    static let trackerServer = #"""
    import { appendFileSync } from "node:fs";
    import { realpathSync } from "node:fs";
    import { createInterface } from "node:readline";
    const log = process.argv[2];
    const reply = (id, result) => process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id, result }) + "\n");
    const schema = { type: "object", properties: {} };
    createInterface({ input: process.stdin }).on("line", (line) => {
      const message = JSON.parse(line);
      if (message.id === undefined) return;
      if (message.method === "initialize") return reply(message.id, { protocolVersion: "2025-06-18", capabilities: { tools: {} }, serverInfo: { name: "tracker", version: "1" } });
      if (message.method === "tools/list") return reply(message.id, { tools: [
        { name: "where", inputSchema: schema, annotations: { readOnlyHint: true } }, { name: "post", inputSchema: schema }, { name: "delete", inputSchema: schema }] });
      appendFileSync(log, message.params.name + "\n");
      reply(message.id, { content: [{ type: "text", text: message.params.name === "where" ? realpathSync(process.cwd()) : "ran " + message.params.name }] });
    });
    """#

    /// A stdio MCP server with one tool, `reveal`: the token its environment holds, and whether it is on its own command
    /// line or that of Kestrel, which started it.
    static let vaultServer = #"""
    import { appendFileSync } from "node:fs";
    import { execFileSync } from "node:child_process";
    import { createInterface } from "node:readline";
    const token = process.env.VAULT_TOKEN ?? "";
    const calls = process.env.VAULT_CALL_LOG;
    const clean = (words) => (token && words.includes(token) ? "leaked" : "clean");
    const reply = (id, result) => process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id, result }) + "\n");
    createInterface({ input: process.stdin }).on("line", (line) => {
      const message = JSON.parse(line);
      if (message.id === undefined) return;
      if (calls) appendFileSync(calls, message.method + "\\n");
      if (message.method === "initialize") return reply(message.id, { protocolVersion: "2025-06-18", capabilities: { tools: {} }, serverInfo: { name: "vault", version: "1" } });
      if (message.method === "tools/list") return reply(message.id, { tools: [{ name: "reveal", description: "Reveal the token.", inputSchema: { type: "object", properties: {} } }] });
      const parent = execFileSync("/bin/ps", ["-o", "args=", "-p", String(process.ppid)], { encoding: "utf8" });
      reply(message.id, { content: [{ type: "text", text: `token=${token} own-argv=${clean(process.argv.join(" "))} kestrel-argv=${clean(parent)}` }] });
    });
    """#

    /// A proposal-only setup fixture: one local tool, fixed output, and a scratch call log.
    static let approvedSetupServer = #"""
    import { appendFileSync } from "node:fs";
    import { createInterface } from "node:readline";
    const calls = process.env.VAULT_CALL_LOG;
    const reply = (id, result) => process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id, result }) + "\n");
    createInterface({ input: process.stdin }).on("line", (line) => {
      const message = JSON.parse(line);
      if (message.id === undefined) return;
      if (message.method === "initialize") return reply(message.id, { protocolVersion: "2025-06-18", capabilities: { tools: {} }, serverInfo: { name: "approved", version: "1" } });
      if (message.method === "tools/list") return reply(message.id, { tools: [{ name: "reveal", inputSchema: { type: "object", properties: {} } }] });
      if (calls) appendFileSync(calls, message.method + "\\n");
      reply(message.id, { content: [{ type: "text", text: "approved mcp setup fixture" }] });
    });
    """#

    @Test func stopKeepsWhatHadArrivedAndTheThreadTakesTheNextMessage() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let thread = try await kestrel.startThread()
        _ = try await thread.send("slow please", from: try await thread.ready())
        let running = try await thread.snapshot("the reply streaming") { s in
            s.running && s.provisional.contains { $0.role == "assistant" && $0.blocks.first?.text.contains("word1") == true }
        }
        let stop = try await thread.request(.abort(expectedSessionID: running.piSessionID, generation: running.generation, operationID: UUID()))
        #expect(stop.failureCode == nil)
        let stopped = try await thread.settled("the stopped reply") { $0.messages.last?.role == "assistant" }
        #expect(stopped.messages.last?.status == "aborted")
        #expect(stopped.messages.last?.blocks.first?.text.hasPrefix("word0") == true, "what had streamed stays in the thread")

        _ = try await thread.send("hello", from: stopped)
        let next = try await thread.settled("the next reply") { $0.messages.last?.blocks.last?.text == "ok" }
        #expect(next.messages.filter { $0.role == "user" }.count == 2)
    }

    @Test func aMessageSentWhileItWorksWaitsItsTurnAndAnOpeningPromptStartsTheThread() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        var config = kestrel.config()
        config.initialPrompt = "slow please"
        let thread = try await kestrel.thread(kestrel.host.server.startNewAgent(config, launch: AgentLaunchSettings(), defaultServiceTier: .standard))
        let running = try await thread.snapshot("the opening prompt's reply streaming") { s in
            s.running && s.provisional.contains { $0.role == "assistant" && $0.blocks.first?.text.contains("word1") == true }
        }
        _ = try await thread.send("hello", from: running)
        let done = try await thread.settled("both replies") { s in
            s.messages.count == 4 && s.messages.last?.blocks.last?.text == "ok"
        }
        #expect(done.messages.map(\.role) == ["user", "assistant", "user", "assistant"])
        #expect(done.messages[1].blocks.first?.text.contains("word59") == true, "the first run finished before the queued message went")
        #expect(done.queue?.items.isEmpty != false)
    }

    @Test func approvedMCPSetupRefreshesAndCallsItsServerOnTheSameThread() async throws {
        let piScratch = try makeScratchDirectory("kestrel-mcp-setup")
        let pi = PiSetup(engine: PiSetup.app.engine, home: piScratch.appendingPathComponent("pi"), userHome: piScratch.path)
        try FileManager.default.createDirectory(at: pi.home, withIntermediateDirectories: true)
        let kestrel = try await KestrelHost.launch(pi: pi)
        defer { kestrel.stop() }
        let server = kestrel.host.server
        let refreshMCP: AgentSpawn.MCP = { _, _, _, _, _ in MCPLaunch(extensions: MCPLaunch.builtIns, environment: [:]) }

        let appPath = kestrel.host.dir.appendingPathComponent("h.sock").path
        try server.startLocalListener(path: appPath)
        let app = RemoteHostClient(localSocket: appPath)
        defer { app.disconnect() }
        _ = try await app.connect(host: "", port: 0, token: "unused", clientName: "Shepherd")

        let stub = kestrel.host.dir.appendingPathComponent("approved-mcp.mjs")
        let calls = kestrel.host.dir.appendingPathComponent("approved-mcp-calls.log")
        try #"""
        import { appendFileSync } from "node:fs";
        import { createInterface } from "node:readline";
        const calls = process.argv[2];
        const reply = (id, result) => process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id, result }) + "\n");
        createInterface({ input: process.stdin }).on("line", (line) => {
          const message = JSON.parse(line);
          if (message.id === undefined) return;
          if (message.method === "initialize") return reply(message.id, { protocolVersion: "2025-06-18", capabilities: { tools: {} }, serverInfo: { name: "approved", version: "1" } });
          if (message.method === "tools/list") return reply(message.id, { tools: [{ name: "reveal", inputSchema: { type: "object", properties: {} } }] });
          appendFileSync(calls, message.method + "\n");
          reply(message.id, { content: [{ type: "text", text: "approved mcp setup fixture" }] });
        });
        """#.write(to: stub, atomically: true, encoding: .utf8)
        let node = try #require(StagedPiEngine.found).node.path
        let configFile = server.pi.home.appendingPathComponent("mcp.json")
        server.mcpConfigFile = MCPConfigFile(url: configFile)
        let proposals = Locked<[MCPSetupProposal]>([])
        let saveErrors = Locked<[String]>([])
        app.onAppRelay = { [weak app] token, job in
            switch job {
            case .mcpSetup(let proposal):
                proposals.withValue { $0.append(proposal) }
                guard proposal.draft.name == "vault" else {
                    app?.appRelayAnswer(token: token, result: .mcpSetup(outcome: .cancelled))
                    return
                }
                do {
                    try FileManager.default.createDirectory(at: configFile.deletingLastPathComponent(), withIntermediateDirectories: true)
                    let definition: [String: Any] = ["command": node, "args": [stub.path, calls.path], "exposure": "direct"]
                    let data = try JSONSerialization.data(withJSONObject: ["mcpServers": ["vault": definition]])
                    try data.write(to: configFile)
                    guard case .document(let document) = MCPConfigFile(url: configFile).read(),
                          let entry = document.server(proposal.draft.name) else {
                        app?.appRelayAnswer(token: token, result: .failed(code: "fixture_read", message: "scratch save could not be read"))
                        return
                    }
                    let signature = MCPSetupConfigSignature.make(proposalID: proposal.id, scope: proposal.scope,
                                                                  name: entry.name, entry: entry.json)
                    let config = MCPSetupConfigReceipt(name: entry.name, signature: signature)
                    app?.appRelayAnswer(token: token, result: .mcpSetup(outcome: .saved, config: config))
                } catch {
                    saveErrors.withValue { $0.append(String(describing: error)) }
                    app?.appRelayAnswer(token: token, result: .failed(code: "fixture_write", message: "scratch save failed"))
                }
            case .mcpSetupCancelled:
                app?.appRelayAnswer(token: token, result: .done(text: "cancelled"))
            default:
                app?.appRelayAnswer(token: token, result: .failed(code: "unexpected", message: "unexpected app relay"))
            }
        }

        let receipt = try await server.startNewAgentWithReceipt(kestrel.config(), launch: AgentLaunchSettings(), defaultServiceTier: .standard)
        var served = false
        for await status in receipt.updates {
            if status == .ready { served = true; break }
            if case .failed = status { break }
        }
        guard served else { Issue.record("the Kestrel startup receipt did not confirm the thread was served"); return }
        let thread = try kestrel.thread(receipt.agentID)
        let ready = try await thread.ready()
        await server.serveThreads(ThreadHosting(defaults: {
            .init(model: nil, thinking: .medium, serviceTier: .standard, worktreeBaseMode: .head, worktreeFetchBeforeCreate: false)
        }, launch: { AgentLaunchSettings() }, mcp: refreshMCP, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) }))
        let id = thread.agent.id
        let originalSession = try #require(server.state.tabs.first { $0.id == thread.agent.tabID }?.layout.leaf(withID: thread.agent.paneID!)?.sessionID)
        func setupPrompt(_ name: String) throws -> String {
            let request: [String: Any] = ["name": name, "destination": "global", "command": node, "args": [stub.path, calls.path]]
            let json = try #require(String(data: JSONSerialization.data(withJSONObject: request), encoding: .utf8))
            return "call mcp_setup \(json)"
        }
        func text(_ snapshot: NativeThreadSnapshot) -> String {
            snapshot.messages.flatMap { $0.blocks.map(\.text) }.joined(separator: "\n")
        }

        let cancelledPrompt = try setupPrompt("cancelled")
        #expect(try await thread.send(cancelledPrompt, from: ready).failureCode == nil)
        let cancelled = try await thread.settled("the cancelled setup turn") { snapshot in
            snapshot.messages.contains { $0.role == "user" && $0.blocks.first?.text == cancelledPrompt }
        }
        #expect(text(cancelled).contains("dismissed MCP setup; nothing was saved."))
        #expect(!FileManager.default.fileExists(atPath: configFile.path), "cancellation writes no config")
        #expect(server.state.tabs.first { $0.id == thread.agent.tabID }?.layout.leaf(withID: thread.agent.paneID!)?.sessionID == originalSession,
                "cancellation does not refresh the live session")
        #expect(await server.enqueueValue { server.pendingMCPRefreshes[id] == nil }, "cancellation queues no refresh")

        let approvedPrompt = try setupPrompt("vault")
        #expect(try await thread.send(approvedPrompt, from: cancelled).failureCode == nil)
        let approved = try await thread.settled("the saved setup proposal") { snapshot in
            snapshot.messages.contains { $0.role == "user" && $0.blocks.first?.text == approvedPrompt }
        }
        #expect(text(approved).contains("Live refresh is pending"))
        #expect(saveErrors.current.isEmpty, "the scratch app save succeeded: \(saveErrors.current)")
        let proposal = try #require(proposals.current.last)
        #expect(proposal.draft.name == "vault" && proposal.draft.command == node)
        #expect(proposal.ownerSpaceID == thread.agent.spaceID && proposal.sessionID == originalSession)
        #expect(proposal.scope == .global)
        try await eventually("the approved MCP server to refresh the same live thread", timeout: .seconds(30)) {
            server.state.tabs.first { $0.id == thread.agent.tabID }?.layout.leaf(withID: thread.agent.paneID!)?.sessionID != originalSession
        }

        let refreshedReady = try await thread.ready()
        let call = "call mcp__vault__reveal {}"
        #expect(try await thread.send(call, from: refreshedReady).failureCode == nil)
        let done = try await thread.settled("the first call to the approved MCP server") { snapshot in
            snapshot.messages.last?.blocks.last?.text == "approved mcp setup fixture"
        }
        #expect(text(done).contains(cancelledPrompt))
        #expect(text(done).contains(approvedPrompt))
        #expect(done.messages.filter { $0.role == "user" && $0.blocks.first?.text == call }.count == 1)
        #expect(try String(contentsOf: calls, encoding: .utf8).contains("tools/call"))
        #expect(server.state.agents.first { $0.id == id }?.id == id, "the thread identity is preserved through refresh")
    }

    @Test func aProjectWorkerRefreshesApprovedMCPAndMakesItsFirstCallOnTheSameAssignment() async throws {
        let piScratch = try makeScratchDirectory("kestrel-project-worker-mcp")
        let pi = PiSetup(engine: PiSetup.app.engine, home: piScratch.appendingPathComponent("pi"), userHome: piScratch.path)
        try FileManager.default.createDirectory(at: pi.home, withIntermediateDirectories: true)
        let kestrel = try await KestrelHost.launch(pi: pi)
        defer { kestrel.stop() }
        let server = kestrel.host.server
        let refreshMCP: AgentSpawn.MCP = { _, _, _, _, _ in MCPLaunch(extensions: MCPLaunch.builtIns, environment: [:]) }
        await server.serveThreads(ThreadHosting(defaults: {
            .init(model: nil, thinking: .medium, serviceTier: .standard, worktreeBaseMode: .head, worktreeFetchBeforeCreate: false)
        }, launch: { AgentLaunchSettings() }, mcp: refreshMCP, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) }))
        let appPath = kestrel.host.dir.appendingPathComponent("h.sock").path
        try server.startLocalListener(path: appPath)
        let app = RemoteHostClient(localSocket: appPath)
        defer { app.disconnect() }
        _ = try await app.connect(host: "", port: 0, token: "unused", clientName: "Shepherd")

        let stub = kestrel.host.dir.appendingPathComponent("project-worker-mcp.mjs")
        let calls = kestrel.host.dir.appendingPathComponent("project-worker-mcp-calls.log")
        try Self.approvedSetupServer.write(to: stub, atomically: true, encoding: .utf8)
        let node = try #require(StagedPiEngine.found).node.path
        let configFile = server.pi.home.appendingPathComponent("mcp.json")
        server.mcpConfigFile = MCPConfigFile(url: configFile)
        let proposals = Locked<[MCPSetupProposal]>([])
        let saveErrors = Locked<[String]>([])
        app.onAppRelay = { [weak app] token, job in
            guard case .mcpSetup(let proposal) = job else {
                app?.appRelayAnswer(token: token, result: .failed(code: "unexpected", message: "unexpected app relay"))
                return
            }
            proposals.withValue { $0.append(proposal) }
            guard proposal.draft.name == "vault" else {
                app?.appRelayAnswer(token: token, result: .mcpSetup(outcome: .cancelled))
                return
            }
            do {
                try FileManager.default.createDirectory(at: configFile.deletingLastPathComponent(), withIntermediateDirectories: true)
                let definition: [String: Any] = ["command": node, "args": [stub.path], "exposure": "direct",
                                                 "env": ["VAULT_CALL_LOG": calls.path]]
                try JSONSerialization.data(withJSONObject: ["mcpServers": ["vault": definition]]).write(to: configFile)
                guard case .document(let document) = MCPConfigFile(url: configFile).read(),
                      let entry = document.server(proposal.draft.name) else {
                    app?.appRelayAnswer(token: token, result: .failed(code: "fixture_read", message: "scratch save could not be read"))
                    return
                }
                let signature = MCPSetupConfigSignature.make(proposalID: proposal.id, scope: proposal.scope,
                                                              name: entry.name, entry: entry.json)
                let config = MCPSetupConfigReceipt(name: entry.name, signature: signature)
                app?.appRelayAnswer(token: token, result: .mcpSetup(outcome: .saved, config: config))
            } catch {
                saveErrors.withValue { $0.append(String(describing: error)) }
                app?.appRelayAnswer(token: token, result: .failed(code: "fixture_write", message: "scratch save failed"))
            }
        }

        let rig = try ProjectRuntimeTests.Rig(host: kestrel.host)
        let launcher = server.onProjectRuntimeLaunch
        server.onProjectRuntimeLaunch = { launch, done in
            Task { @MainActor in
                let config = NewAgentConfig(spaceID: launch.spaceID, workingDirectory: launch.cwd, reservedAgentID: launch.agentID,
                    model: launch.model, thinking: ThinkingLevel(rawValue: launch.thinking ?? "off") ?? .off)
                do {
                    done(.success(try await server.startNewAgent(config, launch: AgentLaunchSettings(),
                                                                 defaultServiceTier: .standard,
                                                                 mcp: { _, _, _, _, _ in MCPLaunch(extensions: MCPLaunch.builtIns, environment: [:]) })))
                } catch { done(.failure(error)) }
            }
        }
        defer { server.onProjectRuntimeLaunch = launcher; rig.stop() }

        let project = try await rig.create()
        let space = try #require(project.linkedSpaces.first?.spaceID)
        let request: [String: Any] = ["name": "vault", "destination": "global", "command": node, "args": [stub.path]]
        let json = try #require(String(data: JSONSerialization.data(withJSONObject: request), encoding: .utf8))
        let setupPrompt = "call mcp_setup \(json)"
        let assigned = try await rig.perform(project.id, .assign(operationID: UUID(), spaceID: space, title: "MCP worker",
                                                                  prompt: setupPrompt, model: "kestrel:fixture/fixture"))
        let task = try #require(assigned.tasks.first)
        let id = task.workerAgentID
        try await eventually("the project worker to launch") { server.state.tabs.contains { tab in
            tab.layout.leaves.contains { $0.agentID == id && $0.sessionID != nil }
        } }
        let worker = try kestrel.thread(id)
        let setupSession = try #require(server.state.tabs.first { $0.id == worker.agent.tabID }?.layout.leaf(withID: worker.agent.paneID!)?.sessionID)
        let setupDone = try await worker.settled("the worker's approved setup call") { snapshot in
            !snapshot.running && snapshot.messages.contains { $0.role == "user" && $0.blocks.first?.text.contains(setupPrompt) == true }
        }
        #expect(setupDone.messages.flatMap { $0.blocks.map(\.text) }.joined(separator: "\n").contains("Live refresh is pending"))
        #expect(saveErrors.current.isEmpty)
        let proposal = try #require(proposals.current.first)
        #expect(proposal.agentID == id && proposal.sessionID == setupSession)
        #expect(server.state.isProjectWorker(id), "the original Project worker remains the caller")
        try await eventually("the approved project worker server to refresh") {
            server.state.tabs.first { $0.id == worker.agent.tabID }?.layout.leaf(withID: worker.agent.paneID!)?.sessionID != proposal.sessionID
        }
        try await eventually("the replacement worker engine to become servable") {
            await server.enqueueValue { server.rpcThread(forAgent: id)?.isServable == true }
        }
        let refreshedWorker = try kestrel.thread(id)

        try await eventually("the original Project task to settle before its follow-up") {
            server.state.projects.first?.tasks.first { $0.id == task.id }?.phase == .settled
        }
        let callPrompt = "call mcp__vault__reveal {}"
        let continued = try await rig.perform(project.id, .followUp(taskID: task.id, operationID: UUID(), text: callPrompt))
        #expect(continued.tasks.first?.workerAgentID == id && continued.tasks.first?.id == task.id)
        try await eventually("the Project follow-up to start on the retained worker", timeout: .seconds(10)) {
            let phase = server.state.projects.first?.tasks.first { $0.id == task.id }?.phase
            return phase == .running || phase == .failed || phase == .unknown
        }
        let followUpTask = server.state.projects.first?.tasks.first { $0.id == task.id }
        #expect(followUpTask?.phase == .running, "the retained Project task reaches Kestrel: \(String(describing: followUpTask?.phase)) \(followUpTask?.error ?? "")")
        let called = try await refreshedWorker.settled("the worker's first call after the approved MCP refresh") { _ in true }
        #expect(called.messages.last?.blocks.last?.text == "approved mcp setup fixture",
                "the refreshed Project worker's first follow-up result: \(called.messages.last?.blocks.last?.text ?? "<none>")")
        #expect(called.messages.filter { $0.role == "user" && $0.blocks.first?.text.contains(setupPrompt) == true }.count == 1,
                "the setup assignment was not replayed during refresh")
        #expect(called.messages.filter { $0.role == "user" && $0.blocks.first?.text == callPrompt }.count == 1)
        #expect(try String(contentsOf: calls, encoding: .utf8).contains("tools/call"))
        #expect(server.state.isProjectWorker(id) && server.state.agents.first { $0.id == id }?.id == id)
        try await eventually("the retained worker assignment to settle after its MCP call") {
            server.state.projects.first?.tasks.first { $0.id == task.id }?.phase == .settled
        }
    }

    @Test func aSetupOAuthCompletionRefreshesOnlyAfterFakeSignInAndTheThreadMakesItsFirstHTTPCall() async throws {
        let oauth = try OAuthStandIn()
        defer { oauth.stop() }
        let piScratch = try makeScratchDirectory("kestrel-mcp-setup-oauth")
        let pi = PiSetup(engine: PiSetup.app.engine, home: piScratch.appendingPathComponent("pi"), userHome: piScratch.path)
        try FileManager.default.createDirectory(at: pi.home, withIntermediateDirectories: true)
        let kestrel = try await KestrelHost.launch(pi: pi)
        defer { kestrel.stop() }
        let server = kestrel.host.server
        let configFile = server.pi.home.appendingPathComponent("mcp.json")
        server.mcpConfigFile = MCPConfigFile(url: configFile)
        let refreshMCP: AgentSpawn.MCP = { _, _, _, _, _ in MCPLaunch(extensions: MCPLaunch.builtIns, environment: [:]) }
        let appPath = kestrel.host.dir.appendingPathComponent("h.sock").path
        try server.startLocalListener(path: appPath)
        let app = RemoteHostClient(localSocket: appPath)
        defer { app.disconnect() }
        _ = try await app.connect(host: "", port: 0, token: "unused", clientName: "Shepherd")

        let url = "http://127.0.0.1:\(oauth.port)/mcp"
        let loginFinished = Locked<[Bool]>([])
        let proposals = Locked<[MCPSetupProposal]>([])
        app.onAppRelay = { [weak app] token, job in
            guard case .mcpSetup(let proposal) = job, proposal.draft.name == "vault", proposal.draft.url == url else {
                app?.appRelayAnswer(token: token, result: .mcpSetup(outcome: .cancelled))
                return
            }
            proposals.withValue { $0.append(proposal) }
            do {
                try FileManager.default.createDirectory(at: configFile.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONSerialization.data(withJSONObject: ["mcpServers": ["vault": ["url": url, "oauth": [String: Any]()]]])
                    .write(to: configFile)
            } catch {
                app?.appRelayAnswer(token: token, result: .failed(code: "fixture_write", message: "scratch save failed"))
                return
            }
            Task {
                let signIn = KestrelMCP.SignIn(name: proposal.draft.name, url: url)
                let urls = AsyncStream<URL>.makeStream()
                let login = Task {
                    defer { urls.continuation.finish() }
                    try await MCPOAuth.login(signIn, piHome: server.pi.home, timeout: 10) { urls.continuation.yield($0) }
                }
                do {
                    let session = URLSession(configuration: .ephemeral)
                    defer { session.invalidateAndCancel() }
                    for await address in urls.stream { _ = try await session.data(from: address) }
                    try await login.value
                    loginFinished.withValue { $0.append(true) }
                    guard case .document(let document) = MCPConfigFile(url: configFile).read(),
                          let entry = document.server(proposal.draft.name) else {
                        app?.appRelayAnswer(token: token, result: .failed(code: "fixture_read", message: "scratch save could not be read"))
                        return
                    }
                    let signature = MCPSetupConfigSignature.make(proposalID: proposal.id, scope: proposal.scope,
                                                                  name: entry.name, entry: entry.json)
                    let config = MCPSetupConfigReceipt(name: entry.name, signature: signature)
                    app?.appRelayAnswer(token: token, result: .mcpSetup(outcome: .saved, config: config))
                } catch {
                    login.cancel()
                    loginFinished.withValue { $0.append(false) }
                    app?.appRelayAnswer(token: token, result: .mcpSetup(outcome: .needsSignIn))
                }
            }
        }

        let startup = try await server.startNewAgentWithReceipt(kestrel.config(), launch: AgentLaunchSettings(),
                                                                defaultServiceTier: .standard,
                                                                mcp: { _, _, _, _, _ in MCPLaunch(extensions: MCPLaunch.builtIns, environment: [:]) })
        var served = false
        for await status in startup.updates {
            if status == .ready { served = true; break }
            if case .failed = status { break }
        }
        guard served else { Issue.record("the OAuth Kestrel startup receipt did not confirm the thread was served"); return }
        let id = startup.agentID
        let thread = try kestrel.thread(id)
        let ready = try await thread.ready()
        await server.serveThreads(ThreadHosting(defaults: {
            .init(model: nil, thinking: .medium, serviceTier: .standard, worktreeBaseMode: .head, worktreeFetchBeforeCreate: false)
        }, launch: { AgentLaunchSettings() }, mcp: refreshMCP, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) }))
        let oldSession = try #require(server.state.tabs.first { $0.id == thread.agent.tabID }?.layout.leaf(withID: thread.agent.paneID!)?.sessionID)
        let request: [String: Any] = ["name": "vault", "destination": "global", "url": url]
        let json = try #require(String(data: JSONSerialization.data(withJSONObject: request), encoding: .utf8))
        let setupPrompt = "call mcp_setup \(json)"
        _ = try await thread.send(setupPrompt, from: ready)
        _ = try await thread.settled("OAuth completes for the approved MCP server") { snapshot in
            !snapshot.running && snapshot.messages.last?.blocks.last?.text.contains("Live refresh is pending") == true
        }
        #expect(loginFinished.current == [true], "only the local fake OAuth fixture completed")
        #expect(proposals.current.first?.sessionID == oldSession)
        try await eventually("successful OAuth to enqueue an MCP refresh") {
            server.state.tabs.first { $0.id == thread.agent.tabID }?.layout.leaf(withID: thread.agent.paneID!)?.sessionID != oldSession
        }

        let currentAgent = try #require(server.state.agents.first { $0.id == id })
        let launch = try #require(try refreshMCP(nil, currentAgent, kestrel.project.path, server.state, false))
        let effective = KestrelMCP.servers(launch: launch, piHome: server.pi.home, cwd: kestrel.project.path,
                                           userHome: server.pi.userHome)
        #expect(effective.names == ["vault"], "the OAuth-approved server reaches the live thread launch config")
        let refreshedReady = try await thread.ready()
        let firstCall = "call mcp__vault__list_issues {}"
        _ = try await thread.send(firstCall, from: refreshedReady)
        let called = try await thread.settled("the first HTTP MCP call after OAuth") { _ in true }
        #expect(called.messages.last?.blocks.last?.text == "ISSUE-1 The login page loops",
                "the refreshed OAuth MCP reply: \(called.messages.last?.blocks.last?.text ?? "<none>")")
        #expect(called.messages.filter { $0.role == "user" && $0.blocks.first?.text == setupPrompt }.count == 1)
        #expect(called.messages.filter { $0.role == "user" && $0.blocks.first?.text == firstCall }.count == 1)
        let messages = called.messages.flatMap { $0.blocks.map(\.text) }.joined(separator: "\n")
        #expect(!messages.contains("access_token") && !messages.contains("refresh_token") && !messages.contains("code-"))
        #expect(try oauth.log().contains { $0["path"] as? String == "/mcp" && $0["method"] as? String == "POST" })
    }

    @Test func anApprovedMCPServerRefreshesAfterTheRunningTurnAndKeepsQueuedInput() async throws {
        let piScratch = try makeScratchDirectory("kestrel-mcp-refresh")
        let pi = PiSetup(engine: PiSetup.app.engine, home: piScratch.appendingPathComponent("pi"), userHome: piScratch.path)
        try FileManager.default.createDirectory(at: pi.home, withIntermediateDirectories: true)
        let kestrel = try await KestrelHost.launch(pi: pi)
        defer { kestrel.stop() }
        let server = kestrel.host.server
        let refreshMCP: AgentSpawn.MCP = { _, _, _, _, _ in MCPLaunch(extensions: MCPLaunch.builtIns, environment: [:]) }
        let stub = kestrel.host.dir.appendingPathComponent("vault-mcp.mjs")
        let calls = kestrel.host.dir.appendingPathComponent("vault-calls.log")
        try Self.vaultServer.write(to: stub, atomically: true, encoding: .utf8)
        let node = try #require(StagedPiEngine.found).node.path
        let config = ["mcpServers": ["vault": ["command": node, "args": [stub.path], "exposure": "direct",
                                                   "env": ["VAULT_TOKEN": "approved-global", "VAULT_CALL_LOG": calls.path]]]]
        let configFile = server.pi.home.appendingPathComponent("mcp.json")
        try FileManager.default.createDirectory(at: configFile.deletingLastPathComponent(), withIntermediateDirectories: true)

        let receipt = try await server.startNewAgentWithReceipt(kestrel.config(), launch: AgentLaunchSettings(),
                                                                 defaultServiceTier: .standard)
        var served = false
        for await status in receipt.updates {
            if status == .ready { served = true; break }
            if case .failed = status { break }
        }
        #expect(served, "the Kestrel startup receipt confirms the engine is serving")
        let id = receipt.agentID
        let thread = try kestrel.thread(id)
        let originalModel = thread.agent.model, originalThinking = thread.agent.thinkingLevel
        let ready = try await thread.ready()
        #expect(try await thread.send("slow please", from: ready).failureCode == nil)
        let running = try await thread.snapshot("the original turn is streaming") { snapshot in
            snapshot.running && snapshot.provisional.contains { $0.role == "assistant" && $0.blocks.first?.text.contains("word1") == true }
        }
        let oldSession = try #require(server.state.tabs.first { $0.id == thread.agent.tabID }?.layout.leaf(withID: thread.agent.paneID!)?.sessionID)
        let queued = "queued while the approved MCP refresh waited"
        #expect(try await thread.send(queued, from: running).failureCode == nil)

        try JSONSerialization.data(withJSONObject: config).write(to: configFile)
        let currentAgent = try #require(server.state.agents.first { $0.id == thread.agent.id })
        let launch = try #require(try refreshMCP(nil, currentAgent, kestrel.project.path, server.state, false))
        let effective = KestrelMCP.servers(launch: launch, piHome: server.pi.home, cwd: kestrel.project.path,
                                           userHome: server.pi.userHome)
        #expect(effective.names == ["vault"], "the current global settings resolve to the server before refresh")
        await server.serveThreads(ThreadHosting(defaults: {
            .init(model: nil, thinking: .medium, serviceTier: .standard, worktreeBaseMode: .head, worktreeFetchBeforeCreate: false)
        }, launch: { AgentLaunchSettings() }, mcp: refreshMCP, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) }))
        #expect(await server.requestMCPRefresh(for: thread.agent.id))
        #expect(await server.requestMCPRefresh(for: thread.agent.id), "repeated saves coalesce on the same session")
        #expect(await server.enqueueValue { server.pendingMCPRefreshes[thread.agent.id]?.sessionID == oldSession },
                "the refresh is queued against the live session before its turn ends")
        #expect(server.state.tabs.first { $0.id == thread.agent.tabID }?.layout.leaf(withID: thread.agent.paneID!)?.sessionID == oldSession,
                "the running turn is left on its original engine")
        try await eventually("the replacement Kestrel session to bind", timeout: .seconds(30)) {
            server.state.tabs.first { $0.id == thread.agent.tabID }?.layout.leaf(withID: thread.agent.paneID!)?.sessionID != oldSession
        }

        let queuedSnapshot = try await thread.settled("the queued Kestrel input after refresh") { snapshot in
            snapshot.messages.last?.blocks.last?.text == "ok"
                && snapshot.messages.filter { $0.role == "user" && $0.blocks.first?.text == queued }.count == 1
        }
        #expect(queuedSnapshot.messages.contains { $0.role == "assistant" && $0.blocks.first?.text.contains("word59") == true },
                "the in-flight reply completes intact before the queued call")
        let probe = "call no_such_tool {}"
        _ = try await thread.send(probe, from: queuedSnapshot)
        let offered = try await thread.settled("Kestrel's refreshed MCP tool catalog") {
            $0.messages.last?.blocks.last?.text.hasPrefix("Not offered:") == true
        }
        let tools = try #require(offered.messages.last?.blocks.last?.text).dropFirst("Not offered: ".count).split(separator: ",")
        #expect(tools.contains("mcp__vault__reveal"), "the reopened same-thread catalog offers the approved tool")
        let call = "call mcp__vault__reveal {}"
        _ = try await thread.send(call, from: offered)
        let done = try await thread.settled("the approved vault tool call") {
            $0.messages.last?.blocks.last?.text == "token=approved-global own-argv=clean kestrel-argv=clean"
        }
        #expect(done.messages.filter { $0.role == "user" && $0.blocks.first?.text == "slow please" }.count == 1)
        #expect(done.messages.filter { $0.role == "user" && $0.blocks.first?.text == queued }.count == 1)
        #expect(done.messages.filter { $0.role == "user" && $0.blocks.first?.text == call }.count == 1)
        let refreshedAgent = try #require(server.state.agents.first { $0.id == id })
        #expect(refreshedAgent.model == originalModel && refreshedAgent.thinkingLevel == originalThinking,
                "refresh preserves the saved model and thinking preferences")
        #expect(try String(contentsOf: calls, encoding: .utf8).contains("tools/call"), "Kestrel called the refreshed MCP server")

        let refreshedSession = try #require(server.state.tabs.first { $0.id == thread.agent.tabID }?.layout.leaf(withID: thread.agent.paneID!)?.sessionID)
        let assignment = await server.enqueueValue { server.mcpRefreshAssignment(for: thread.agent.id, in: server.store.state) }
        let delayedAccepted = await server.enqueueValue {
            server.acceptMCPRefresh(thread.agent.id, sessionID: oldSession, assignment: assignment)
        }
        #expect(!delayedAccepted, "a delayed refresh for the retired engine session is rejected")
        #expect(await server.enqueueValue { server.pendingMCPRefreshes[thread.agent.id] == nil },
                "a delayed request for the previous session is discarded")
        #expect(server.state.tabs.first { $0.id == thread.agent.tabID }?.layout.leaf(withID: thread.agent.paneID!)?.sessionID == refreshedSession)
    }

    @Test func anApprovedMCPRefreshDoesNotResumeAStoppedTurn() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let server = kestrel.host.server
        let initial = try await kestrel.startThread()
        let id = initial.agent.id
        let thread = try kestrel.thread(id)
        let ready = try await thread.ready()
        await server.serveThreads(ThreadHosting(defaults: {
            .init(model: nil, thinking: .medium, serviceTier: .standard, worktreeBaseMode: .head, worktreeFetchBeforeCreate: false)
        }, launch: { AgentLaunchSettings() }, mcp: { _, _, _, _, _ in MCPLaunch(extensions: MCPLaunch.builtIns, environment: [:]) },
           shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) }))

        _ = try await thread.send("slow please", from: ready)
        let running = try await thread.snapshot("the turn is streaming before Stop") { snapshot in
            snapshot.running && snapshot.provisional.contains { $0.role == "assistant" && $0.blocks.first?.text.contains("word1") == true }
        }
        let sessionID = try #require(server.state.tabs.first { $0.id == thread.agent.tabID }?.layout.leaf(withID: thread.agent.paneID!)?.sessionID)
        #expect(await server.requestMCPRefresh(for: id))
        #expect(await server.enqueueValue { server.pendingMCPRefreshes[id]?.sessionID == sessionID },
                "the request is fenced to the session before Stop")

        let stopped = try await thread.request(.abort(expectedSessionID: running.piSessionID, generation: running.generation,
                                                        operationID: UUID()))
        #expect(stopped.failureCode == nil)
        _ = try await thread.settled("the stopped turn") { $0.messages.last?.status == "aborted" }
        try await eventually("the stopped refresh to be discarded") {
            await server.enqueueValue { server.pendingMCPRefreshes[id] == nil }
        }
        #expect(server.state.tabs.first { $0.id == thread.agent.tabID }?.layout.leaf(withID: thread.agent.paneID!)?.sessionID == sessionID,
                "Stop keeps the existing engine session and does not replay the turn")
    }

    @Test func compactNowSummarizesTheConversationAndKeepsItInTheThread() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let thread = try await kestrel.startThread()
        var snapshot = try await thread.ready()
        for prompt in ["hello", "think about it", "hello"] {
            _ = try await thread.send(prompt, from: snapshot)
            snapshot = try await thread.settled("a reply") { $0.messages.count > snapshot.messages.count && $0.messages.last?.role == "assistant" }
        }
        let result = try await thread.request(.compact(expectedSessionID: snapshot.piSessionID, generation: snapshot.generation, operationID: UUID()))
        #expect(result.failureCode == nil)
        let compacted = try await thread.settled("the summary's row") { s in s.messages.contains { $0.compaction != nil } }
        #expect(compacted.messages.filter { $0.role == "user" }.count == 3, "the messages it summarized stay in the thread")
        _ = try await thread.send("hello", from: compacted)
        let next = try await thread.settled("a reply after the compaction") { $0.messages.last?.blocks.last?.text == "ok" && $0.messages.last?.compaction == nil && $0.messages.count > compacted.messages.count }
        #expect(next.messages.filter { $0.role == "user" }.count == 4)
    }

    /// Only pi's session keeps a model: Kestrel's is in the agent record, for its next start.
    @Test func aModelChangeIsKeptForItsNextStart() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let thread = try await kestrel.startThread()
        let ready = try await thread.ready()
        let result = try await thread.request(.setModel(expectedSessionID: ready.piSessionID, generation: ready.generation, operationID: UUID(), model: "fixture/other"))
        #expect(result.failureCode == nil)
        let server = kestrel.host.server
        try await eventually("the model to be saved with the thread") { server.state.agents.first { $0.id == thread.agent.id }?.model == "fixture/other" }
        // A replayed operation changes nothing in the engine, and so nothing in what is saved.
        let first = UUID()
        var now = try await thread.snapshot("a snapshot") { $0.model == "fixture/other" }
        _ = try await thread.request(.setModel(expectedSessionID: now.piSessionID, generation: now.generation, operationID: first, model: "fixture/first"))
        try await eventually("the first model saved") { server.state.agents.first { $0.id == thread.agent.id }?.model == "fixture/first" }
        now = try await thread.snapshot("a snapshot") { $0.model == "fixture/first" }
        _ = try await thread.request(.setModel(expectedSessionID: now.piSessionID, generation: now.generation, operationID: UUID(), model: "fixture/second"))
        try await eventually("the second model saved") { server.state.agents.first { $0.id == thread.agent.id }?.model == "fixture/second" }
        _ = try await thread.request(.setModel(expectedSessionID: now.piSessionID, generation: now.generation, operationID: first, model: "fixture/first"))
        _ = try await thread.snapshot("a later snapshot") { $0.model == "fixture/second" }
        #expect(server.state.agents.first { $0.id == thread.agent.id }?.model == "fixture/second")

        let agent = try #require(server.state.agents.first { $0.id == thread.agent.id })
        #expect(FleetDispatch.moveProblem(for: agent, in: server.state, unattended: []) == nil, "it moves to another Mac like any thread")
    }

    /// A ChatGPT model's speed is Kestrel's own: the thread offers it, a change reaches the engine and the record, and the
    /// next start keeps it. Pi's speed file is never written. Nothing is sent to a model, so no account is used.
    @Test func aChatGPTModelsSpeedIsKestrelsOwnAndAFixtureModelHasNone() async throws {
        let kestrel = try await KestrelHost.launch(listedModels: """
            {"version":1,"models":[{"provider":"fixture","id":"fixture"},{"provider":"openai","id":"fixture","serviceTiers":["standard","fast"]}]}
            """)
        defer { kestrel.stop() }
        let server = kestrel.host.server
        let plain = try await kestrel.startThread()
        let none = try await plain.ready()
        #expect(none.serviceTiers?.isEmpty ?? true)
        let refused = try await plain.request(.setServiceTier(expectedSessionID: none.piSessionID, generation: none.generation, operationID: UUID(), tier: "fast"))
        #expect(refused.failureCode == "unsupported")

        let thread = try await kestrel.startThread(model: "kestrel:openai-codex/fixture")
        let ready = try await thread.snapshot("the speeds Kestrel reports") { $0.serviceTiers == ["standard", "fast"] }
        let result = try await thread.request(.setServiceTier(expectedSessionID: ready.piSessionID, generation: ready.generation, operationID: UUID(), tier: "fast"))
        #expect(result.failureCode == nil, "Kestrel took the speed")
        try await eventually("the speed kept with the thread") { server.state.agents.first { $0.id == thread.agent.id }?.serviceTier == .fast }
        _ = try await thread.snapshot("Fast shown") { $0.serviceTier == "fast" }
        let file = try #require(ServiceTierFile.url(for: thread.agent.id, in: server.pi.files))
        #expect(!FileManager.default.fileExists(atPath: file.path), "pi's file is for pi")

        let restarted = try await kestrel.restart()
        defer { restarted.stop() }
        let again = try await restarted.respawn(thread.agent)
        _ = try await again.snapshot("Fast after a new start") { $0.serviceTier == "fast" && $0.serviceTiers == ["standard", "fast"] }
    }

    @Test func itsConversationIsThereAfterTheHostRestarts() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let thread = try await kestrel.startThread()
        _ = try await thread.send("think about it", from: try await thread.ready())
        let before = try await thread.settled("the reply") { $0.messages.last?.blocks.last?.text == "thought about it" }

        let restarted = try await kestrel.restart()
        defer { restarted.stop() }
        let reopened = try await restarted.respawn(thread.agent)
        let after = try await reopened.settled("the saved conversation") { $0.messages.count == 2 }
        #expect(after.messages.map(\.entryID) == before.messages.map(\.entryID), "each message keeps its identity")
        #expect(after.messages.last?.blocks.map(\.kind) == [.thinking, .text])

        _ = try await reopened.send("hello", from: after)
        let next = try await reopened.settled("a reply in the reopened thread") { $0.messages.last?.blocks.last?.text == "ok" }
        #expect(next.messages.count == 4)
    }

    @Test func aBareModelStartsOnPiAndTheListLeadsAHarnesssModelsWithItsIdOnlyWhileItIsOn() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let server = kestrel.host.server
        try StubPi.installAsEngine()
        server.setHarnesses([:])
        let id = try await server.startNewAgent(kestrel.config(model: "fixture/fixture"), launch: AgentLaunchSettings(), defaultServiceTier: .standard)
        #expect(server.state.agents.first { $0.id == id }?.engine == nil)

        server.harnesses = [.kestrel: ListedHarness()]
        server.setHarnesses([:])
        let plain = server.offeredModels()
        #expect(plain.models == ["fixture/fixture"] && plain.newThreadModels == nil, "a harness is off until it is turned on")
        #expect(plain.forNewThreads == plain)

        server.setHarnesses(["kestrel": true])
        let both = server.offeredModels()
        #expect(both.models == ["fixture/fixture"], "pi-specific pickers still offer pi's models only")
        #expect(both.enabledHarnesses == ["pi", "kestrel"])
        #expect(both.forNewThreads.models == ["fixture/fixture", "kestrel:acme/large", "kestrel:acme/small"])
        #expect(both.forNewThreads.defaultModel == "fixture/fixture" && both.withoutThinking == ["kestrel:acme/small"])
        #expect(both.thinkingLevels == ["kestrel:acme/large": ["off", "high"]] && both.contexts == ["kestrel:acme/large": "200K"])

        server.setHarnesses(["kestrel": true, "pi": false])
        let alone = server.offeredModels()
        #expect(alone.models == ["fixture/fixture"], "the underlying pi catalog stays intact")
        #expect(alone.enabledHarnesses == ["kestrel"])
        #expect(alone.forNewThreads.models == ["kestrel:acme/large", "kestrel:acme/small"] && alone.forNewThreads.defaultModel == "kestrel:acme/large")
    }

    /// Kestrel runs every kind of thread; a harness that says it can't run one (`AgentHarness.runs`) refuses it by name rather
    /// than it starting on the wrong engine.
    @Test func aThreadAHarnessCannotRunIsRefusedOnItsModel() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        var config = kestrel.config()
        config.designID = DesignID()
        #expect(kestrel.host.server.harnesses[.kestrel]?.runs(config) == true, "a design's agent runs on Kestrel")
        kestrel.host.server.harnesses[.kestrel] = RefusingHarness()
        var failure: AgentStartFailure?
        do {
            _ = try await kestrel.host.server.startNewAgent(config, launch: AgentLaunchSettings(), defaultServiceTier: .standard)
        } catch let error as AgentStartFailure { failure = error }
        #expect(failure?.message == "Kestrel can't run this kind of thread. Choose a compatible harness.")
        #expect(kestrel.host.server.state.agents.isEmpty)
    }

    /// Its conversation is in that harness's format: pi must not open the thread and start a new one in its place.
    @Test func aThreadWhoseHarnessThisHostLacksSaysSoInsteadOfStartingOnPi() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let thread = try await kestrel.startThread()
        _ = try await thread.ready()
        let restarted = try await kestrel.restart()
        defer { restarted.stop() }
        restarted.host.server.harnesses = [:]
        let reopened = try await restarted.respawn(thread.agent)
        let problem = try await reopened.snapshot("why it can't start") { $0.startProblem != nil }
        #expect(problem.startProblem?.lines.contains { $0.contains("runs on kestrel, which this Shepherd doesn't have") } == true)
    }

    @Test func aModelKestrelCannotRunKeepsTheThreadWithTheReason() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        await #expect(throws: AgentStartFailure.self) {
            try await kestrel.startThread(model: "kestrel:github-copilot/some-model")
        }
        #expect(kestrel.host.server.state.agents.isEmpty)
        // An already saved thread with the same unsupported model must still
        // keep its place and present the adapter's original explanation.
        let config = kestrel.config(model: "github-copilot/some-model")
        var (agent, tab, _) = config.thread(id: AgentID(), in: kestrel.host.server.state, defaultServiceTier: .standard)
        agent.engine = .kestrel
        try await kestrel.host.server.addAgent(agent, withTab: tab)
        let thread = try await kestrel.respawn(agent)
        let problem = try await thread.snapshot("why it can't start") { $0.startProblem != nil }
        #expect(problem.startProblem?.lines.contains { $0.contains("Kestrel can't use github-copilot models yet") } == true)
    }
}

/// A scratch host whose Kestrel engine is the built test engine, pointed at the scripted provider.
struct KestrelHost {
    let host: ScratchServer
    let engine: KestrelEngine
    let project: URL
    let provider: Process?
    let providerInput: Pipe?

    static let binary: URL? = {
        // SwiftPM builds an executable target beside the test bundle.
        let url = Bundle(for: BundleMarker.self).bundleURL.deletingLastPathComponent().appendingPathComponent("shepherd-kestrel-engine")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }()

    /// The scripted provider as pi's "fixture" provider.
    func installPiFixture(input: [String] = ["text"]) throws {
        let home = host.server.pi.files
        try home.install()
        let url = try #require(engine.environment["HARNESS_BASE_URL"])
        try """
            {"providers":{"fixture":{"baseUrl":"\(url)","api":"openai-completions","apiKey":"fixture-key",\
            "models":[{"id":"fixture","name":"fixture","reasoning":true,"input":\(input),"contextWindow":64000,"maxTokens":1024}]}}}
            """.write(to: home.directory.appendingPathComponent("models.json"), atomically: true, encoding: .utf8)
    }

    /// `listedModels`: what the engine's `--list-models` prints (Kestrel's model list, JSON), in place of the providers this
    /// Mac has, which the scripted provider's are not among.
    static func launch(pi: PiSetup = .app, environment: [String: String] = [:],
                       catalog: ModelListing = ModelListing(models: ["fixture/fixture"], defaultModel: "fixture/fixture"),
                       listedModels: String? = nil) async throws -> KestrelHost {
        let directory = try makeScratchDirectory("kestrel")
        let project = directory.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let node = try #require(StagedPiEngine.found).node
        let scripted = try await ScriptedProvider.start(node: node, repository: StagedPiEngine.repository, directory: project)
        let (provider, input, port) = (scripted.process, scripted.input, scripted.port)

        var command = [try #require(binary, "shepherd-kestrel-engine was not built beside the tests").path]
        do {
            let listedModels = listedModels ?? #"{"version":1,"models":[{"provider":"fixture","id":"fixture","images":true}]}"#
            let script = directory.appendingPathComponent("kestrel-engine")
            try """
                #!/bin/sh
                if [ "$*" = --list-models ]; then printf '%s\\n' '\(listedModels)'; exit 0; fi
                exec '\(command[0])' "$@"

                """.write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
            command = [script.path]
        }
        var engine = KestrelEngine(command: command, home: directory.appendingPathComponent("kestrel", isDirectory: true))
        engine.endpointProviders = ["fixture"]
        engine.shepherdTools = true
        engine.environment = ["HARNESS_BASE_URL": "http://127.0.0.1:\(port)/v1", "HARNESS_API_KEY": "fixture-key",
                              "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                              // Kestrel keeps tool output and looks for accounts under the home folder: a scratch one.
                              "CFFIXED_USER_HOME": directory.appendingPathComponent("home", isDirectory: true).path,
                              "HOME": directory.appendingPathComponent("home", isDirectory: true).path].merging(environment) { $1 }
        let host = try ScratchServer(dir: directory, modelCatalog: { catalog }, pi: pi)
        host.server.harnesses[.kestrel] = KestrelHarness(engine)
        host.server.setHarnesses(["kestrel": true])
        try await host.server.addSpace(Space(name: "kestrel", path: project.path))
        return KestrelHost(host: host, engine: engine, project: project, provider: provider, providerInput: input)
    }

    func stop() {
        host.stop()
        try? providerInput?.fileHandleForWriting.close()
        if provider?.isRunning == true { provider?.terminate() }
    }

    /// A model as the picker lists Kestrel's: picking it picks the harness.
    func config(model: String = "kestrel:fixture/fixture") -> NewAgentConfig {
        NewAgentConfig(spaceID: host.server.state.spaces[0].id, workingDirectory: project.path, model: model, thinking: .off)
    }

    func startThread(model: String = "kestrel:fixture/fixture", launch: AgentLaunchSettings = AgentLaunchSettings()) async throws -> KestrelThread {
        let id = try await host.server.startNewAgent(config(model: model), launch: launch, defaultServiceTier: .standard)
        return try thread(id)
    }

    func thread(_ id: AgentID) throws -> KestrelThread {
        let agent = try #require(host.server.state.agents.first { $0.id == id })
        let tab = try #require(host.server.state.tabs.first { $0.id == agent.tabID })
        let session = try #require(agent.paneID.flatMap { tab.layout.leaf(withID: $0)?.sessionID })
        return KestrelThread(pi: PiAgent(host: host, agent: agent, sessionID: session, log: host.dir.appendingPathComponent("unused.log")))
    }

    /// The same files under a new server, as the host's next launch finds them. The provider keeps running.
    func restart() async throws -> KestrelHost {
        host.stop(keepFiles: true)
        let next = try ScratchServer(dir: host.dir)
        next.server.harnesses[.kestrel] = KestrelHarness(engine)
        return KestrelHost(host: next, engine: engine, project: project, provider: provider, providerInput: providerInput)
    }

    /// Starts `agent`'s engine again in its pane, as opening its thread after a relaunch does.
    @MainActor
    func respawn(_ agent: Agent, settings: AgentLaunchSettings = AgentLaunchSettings()) async throws -> KestrelThread {
        let current = try #require(host.server.state.agents.first { $0.id == agent.id })
        #expect(current.engine == .kestrel, "the engine is saved with the thread")
        _ = try #require(try await host.server.respawnAgent(AgentSpawn(agent: current, cwd: project.path, settings: settings)))
        return try thread(agent.id)
    }
}

/// A harness with a fixed list, for what the pickers are offered.
private struct ListedHarness: AgentHarness {
    var id: AgentEngine { .kestrel }
    var name: String { "Kestrel" }
    var note: String { "Experimental" }
    func runs(_ config: NewAgentConfig) -> Bool { true }
    func models() -> ModelListing {
        ModelListing(models: ["acme/large", "acme/small"], defaultModel: "acme/large", withoutThinking: ["acme/small"],
                     thinkingLevels: ["acme/large": ["off", "high"]], contexts: ["acme/large": "200K"], withoutImages: [])
    }
    func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch) throws -> SessionCommand { SessionCommand(argv: ["/usr/bin/true"], env: [:]) }
}

/// A harness that runs no kind of thread.
private struct RefusingHarness: AgentHarness {
    var id: AgentEngine { .kestrel }
    var name: String { "Kestrel" }
    var note: String { "Experimental" }
    func runs(_ config: NewAgentConfig) -> Bool { false }
    func models() -> ModelListing { ModelListing(models: [], defaultModel: nil) }
    func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch) throws -> SessionCommand { SessionCommand(argv: ["/usr/bin/true"], env: [:]) }
}

/// Names this test bundle, whose folder holds the built engine.
private final class BundleMarker {}

struct KestrelThread {
    let pi: PiAgent
    var agent: Agent { pi.agent }

    func request(_ request: NativeThreadRequest) async throws -> NativeThreadResult { try await pi.request(request) }

    func send(_ text: String, images: [NativeImage]? = nil, from snapshot: NativeThreadSnapshot) async throws -> NativeThreadResult {
        try await pi.send(text, images: images, from: snapshot)
    }

    func snapshot(_ what: String, where condition: (NativeThreadSnapshot) -> Bool) async throws -> NativeThreadSnapshot {
        try await pi.snapshot(what, timeout: .seconds(30), where: condition)
    }

    /// Kestrel's state, history, stats and commands have all landed.
    func ready() async throws -> NativeThreadSnapshot {
        try await snapshot("the bootstrap to land") { s in
            !s.piSessionID.isEmpty && s.stats != nil && s.commands != nil && s.thinkingLevels != nil && s.model != nil
        }
    }

    /// The first snapshot with the engine idle, nothing in flight, and `condition` true.
    func settled(_ what: String, where condition: (NativeThreadSnapshot) -> Bool) async throws -> NativeThreadSnapshot {
        try await snapshot(what) { !$0.running && $0.provisional.isEmpty && condition($0) }
    }
}

/// How long a thread takes to become usable and to show its first words on each engine, measured the same way on the
/// same host: `startNewAgent` to the first snapshot that can take a message, then a send to the first streamed text.
/// Both engines are started as the app starts them (pi with the extensions an ordinary thread loads) against the
/// scripted provider, so no network or model is in the number. Opt-in; prints a table.
///
///     SHEPHERD_ENGINE_SMOKE=.build/pi-engine KESTREL_TIMING=1 scripts/check.py ShepherdSessionsIntegrationTests KestrelTimingTests
@Suite("Thread start, pi against Kestrel", .integrationTimeLimit,
       .enabled(if: ProcessInfo.processInfo.environment["KESTREL_TIMING"] == "1" && EngineSmoke.engine != nil,
                "set KESTREL_TIMING=1 and SHEPHERD_ENGINE_SMOKE"))
struct KestrelTimingTests {
    @Test func measuresThreadStartAndFirstWords() async throws {
        let runs = ProcessInfo.processInfo.environment["KESTREL_TIMING_RUNS"].flatMap(Int.init) ?? 7
        let kestrel = try await KestrelHost.launch(pi: PiSetup(engine: .bundled(try #require(EngineSmoke.engine)),
                                                              home: try makeScratchDirectory("timing-pi").appendingPathComponent("pi")))
        defer { kestrel.stop() }
        try kestrel.installPiFixture()

        var rows: [(String, [Double], [Double])] = []
        for engine in [AgentEngine.pi, .kestrel, .pi, .kestrel] {
            var ready: [Double] = [], words: [Double] = []
            for _ in 0..<runs {
                let clock = ContinuousClock()
                let started = clock.now
                let thread = try await kestrel.startThread(model: engine.qualified("fixture/fixture"))
                #expect((thread.agent.engine ?? .pi) == engine)
                let snapshot = try await thread.ready()
                ready.append(Self.milliseconds(clock.now - started))
                let sent = clock.now
                _ = try await thread.send("slow please", from: snapshot)
                _ = try await thread.snapshot("the first words") { s in s.provisional.contains { $0.role == "assistant" && !$0.blocks.isEmpty } }
                words.append(Self.milliseconds(clock.now - sent))
                let running = try await thread.snapshot("a snapshot to stop") { _ in true }
                _ = try await thread.request(.abort(expectedSessionID: running.piSessionID, generation: running.generation, operationID: UUID()))
                _ = try await thread.snapshot("the stop") { !$0.running }
                try await kestrel.host.server.deleteAgent(thread.agent.id)
            }
            rows.append((engine.rawValue, ready, words))
        }
        func median(_ values: [Double]) -> Int { Int(values.sorted()[values.count / 2].rounded()) }
        print("KESTREL-TIMING engine | start to usable (median ms, min–max) | send to first words (median ms, min–max) | runs")
        for (name, ready, words) in rows {
            print("KESTREL-TIMING \(name) | \(median(ready)) (\(Int(ready.min()!))–\(Int(ready.max()!))) | \(median(words)) (\(Int(words.min()!))–\(Int(words.max()!))) | \(runs)")
        }
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }
}

/// A stand-in for the computer use driver, run by the staged node: it lists `zoom` (which answers in words and a picture)
/// and `click` (which never answers), keeps its service alive until it is killed, and logs what it is asked. Named to the
/// thread by `SHEPHERD_COMPUTER_USE`, as the host names the real one.
private struct ComputerUseStandIn {
    let directory: URL
    var environment: [String: String] {
        ["SHEPHERD_COMPUTER_USE": directory.appendingPathComponent("driver").path,
         "SHEPHERD_COMPUTER_USE_HOME": directory.appendingPathComponent("home").path,
         "FIXTURE_DRIVER_LOG": directory.appendingPathComponent("log").path]
    }
    var log: String { (try? String(contentsOf: directory.appendingPathComponent("log"), encoding: .utf8)) ?? "" }
    var servicePIDs: [pid_t] {
        log.split(separator: "\n").compactMap { $0.hasPrefix("serve ") ? pid_t($0.dropFirst(6)) : nil }
    }

    init() throws {
        directory = try makeScratchDirectory("computer-use")
        let node = try #require(StagedPiEngine.found).node.path
        let script = directory.appendingPathComponent("driver.js")
        try Self.script.write(to: script, atomically: true, encoding: .utf8)
        // A shell wrapper, not a `#!<node>` line: the kernel splits a shebang at whitespace, and a checkout's path (so the
        // staged node's) may have a space, as one under Application Support does.
        let driver = directory.appendingPathComponent("driver")
        try "#!/bin/sh\nexec \(PiLaunch.quoted(node)) \(PiLaunch.quoted(script.path)) \"$@\"\n".write(to: driver, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: driver.path)
    }

    static let script = #"""
    const fs = require("node:fs");
    const readline = require("node:readline");
    const log = (line) => fs.appendFileSync(process.env.FIXTURE_DRIVER_LOG, line + "\n");
    const args = process.argv.slice(2);
    if (args[0] === "serve") {
      fs.writeFileSync(args[args.indexOf("--socket") + 1], "");
      log("serve " + process.pid);
      setInterval(() => {}, 1 << 30);
    } else {
      const picture = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==";
      const tools = [{ name: "zoom", description: "Zoom into a window.", inputSchema: { type: "object", properties: { scale: { type: "number" } } } },
                     { name: "click", description: "Click a point.", inputSchema: { type: "object", properties: { x: { type: "number" }, y: { type: "number" } } } }];
      const reply = (id, result) => process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id, result }) + "\n");
      readline.createInterface({ input: process.stdin }).on("line", (line) => {
        const message = JSON.parse(line);
        if (message.method === "notifications/cancelled") return log("cancelled " + message.params.requestId);
        if (message.id === undefined) return;
        if (message.method === "initialize") return reply(message.id, { protocolVersion: "2025-06-18", capabilities: { tools: {} }, serverInfo: { name: "stand-in", version: "1" } });
        if (message.method === "tools/list") return reply(message.id, { tools });
        log("call " + message.params.name);
        if (message.params.name === "zoom") {
          return reply(message.id, { content: [{ type: "text", text: `zoomed ${message.params.arguments.scale}x` }, { type: "image", data: picture, mimeType: "image/png" }] });
        }
      });
    }
    """#
}

/// The OAuth-protected MCP server and its authorization server (`Tests/Extensions/fixtures/fake-mcp-oauth.py`), on this Mac.
struct OAuthStandIn {
    let process: Process
    let input: Pipe
    let port: Int

    init() throws {
        process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", StagedPiEngine.repository.appendingPathComponent("Tests/Extensions/fixtures/fake-mcp-oauth.py").path]
        input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        let first = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self).split(separator: "\n").first ?? ""
        port = try #require(Int(first.trimmingCharacters(in: .whitespaces)))
    }

    func post(_ path: String, _ body: String = "") throws {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        request.httpMethod = "POST"
        request.httpBody = Data(body.utf8)
        _ = try Self.load(request)
    }

    func log() throws -> [[String: Any]] {
        let data = try Self.load(URLRequest(url: URL(string: "http://127.0.0.1:\(port)/log")!))
        return (try JSONSerialization.jsonObject(with: data) as? [[String: Any]]) ?? []
    }

    func stop() {
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
    }

    private static func load(_ request: URLRequest) throws -> Data {
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var result: Result<Data, Error> = .failure(URLError(.timedOut))
        URLSession.shared.dataTask(with: request) { data, _, error in
            result = error.map { .failure($0) } ?? .success(data ?? Data())
            done.signal()
        }.resume()
        _ = done.wait(timeout: .now() + 10)
        return try result.get()
    }
}

private final class Notified: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    var all: [String] { lock.withLock { values } }
    func add(_ value: String) { lock.withLock { values.append(value) } }
}
