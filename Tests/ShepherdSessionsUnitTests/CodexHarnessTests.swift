import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdTestKit
@testable import ShepherdSessions

@Suite("Codex harness")
struct CodexHarnessTests {
    private static let ready = CodexInstallation.Status.ready(version: "0.154.0", binary: URL(fileURLWithPath: "/fixture/bin/codex"))

    private func make(_ found: CodexInstallation.Status?, home: URL = URL(fileURLWithPath: "/fixture/codex")) -> CodexHarness {
        CodexHarness(home: home, discovery: CodexDiscovery(found: found))
    }

    @Test func itIsOffUntilInstalledAndNeedsAUsableCodex() {
        let nowhere = URL(fileURLWithPath: "/nonexistent/codex-offer")
        let offer = HarnessOffer(pi: PiSetup(engine: .missing(app: nowhere), home: nowhere))
        _ = offer.set(["codex": true])
        #expect(offer.runtimeStore(for: .codex) != nil && offer.codex.snapshot == .missing)
        #expect(!offer.isOn(.codex), "a switch turned on before the install starts nothing")
        _ = offer.set([:])
        offer.codex = CodexDiscovery(found: Self.ready)
        #expect(!offer.isOn(.codex))
        _ = offer.set(["codex": true])
        #expect(offer.isOn(.codex))
        for found in [nil, .missing, .unsigned, .unreadable, .tooOld(version: "0.140.0")] as [CodexInstallation.Status?] {
            offer.codex = CodexDiscovery(found: found)
            #expect(!offer.isOn(.codex))
        }
    }

    @Test func itsRowSaysWhatWasFound() throws {
        let cases: [(CodexInstallation.Status?, String, Bool?)] = [
            (nil, "Checking", nil),
            (.missing, "Not installed", false),
            (.tooOld(version: "0.140.0"), "0.140.0, needs 0.154.0", false),
            (.unsigned, "Not signed by OpenAI", false),
            (.unreadable, "Couldn’t read its version", false),
            (Self.ready, "0.154.0", true),
        ]
        for (found, note, installed) in cases {
            let row = try #require(AgentHarnesses.rows([make(found)], switched: ["codex": true]).last)
            #expect(row == HostSettings.Harness(id: "codex", name: "Codex", note: note, on: installed == true, installed: installed))
        }
    }

    /// A paired Mac or a phone shows a host's reason as its own.
    @Test func aReasonAnotherDeviceShowsNamesNoMac() throws {
        for found in [nil, .missing, .unsigned, .unreadable, .tooOld(version: "0.140.0")] as [CodexInstallation.Status?] {
            let reason = try #require(CodexDiscovery(found: found).unavailableReason)
            #expect(!reason.localizedCaseInsensitiveContains("this Mac"), "\(reason)")
        }
    }

    @Test func aMoveToItCarriesAGoalAndNoTurnHeldPartWay() {
        let harness: any AgentHarness = make(Self.ready)
        #expect(harness.keepsGoals && !harness.continuesInterruptedTurns)
    }

    @Test func versionsAreReadFromCodexsLineAndComparedAsNumbers() {
        #expect(CodexInstallation.version(in: "codex-cli 0.154.0\n") == "0.154.0")
        #expect(CodexInstallation.version(in: "WARNING: something 1.2.3\ncodex-cli 0.160.1-alpha.2\n") == "0.160.1")
        for output in ["", "0.154.0", "codex 0.154.0", "codex-cli 0.154"] {
            #expect(CodexInstallation.version(in: output) == nil, "\(output)")
        }
        #expect(!CodexInstallation.isSupported("0.99.0"))
        #expect(!CodexInstallation.isSupported("0.153.9"))
        #expect(CodexInstallation.isSupported("0.154.0"))
        #expect(CodexInstallation.isSupported("0.1000.0"))
        #expect(CodexInstallation.isSupported("1.0.0"))
    }

    @Test func aModelNeedsOpenAIsPrefixASafeIdAndAUsableCodex() throws {
        let harness = make(Self.ready)
        try harness.check(model: "openai/gpt-fixture-1.2")
        for model in ["openai/", "meta/x", "gpt", "openai/a/b", "openai/a b", "openai-codex/x"] {
            #expect(throws: CodexHarness.Problem.self, "\(model)") { try harness.check(model: model) }
        }
        let old = #expect(throws: CodexHarness.Problem.self) { try self.make(.tooOld(version: "0.140.0")).check(model: "openai/a") }
        #expect(old?.description == "Codex 0.140.0 is too old. Update it to 0.154.0 or later.")
    }

    @Test func codexsModelsAndPisCodexProviderStayDistinct() {
        #expect(AgentEngine.codex.qualified("openai/x") == "codex:openai/x")
        #expect(AgentEngine.parse("codex:openai/x").engine == .codex)
        #expect(AgentEngine.parse("openai-codex/x").engine == .pi)
    }

    @Test func noKeyAndNoOutsideHomeReachesCodex() {
        let inherited = ["HOME": "/home/fixture", "PATH": "/inherited", "SHELL": "/bin/zsh", "OPENAI_API_KEY": "shell",
                         "CODEX_API_KEY": "shell", "CODEX_ACCESS_TOKEN": "shell", "CODEX_HOME": "/home/fixture/.codex",
                         "SHEPHERD_SOCKET": "unrelated"]
        #expect(CodexHarness.processEnvironment(inherited: inherited, loginPath: "/login/bin", home: URL(fileURLWithPath: "/fixture/codex"))
                == ["HOME": "/home/fixture", "PATH": "/login/bin", "SHELL": "/bin/zsh", "CODEX_HOME": "/fixture/codex"])
        #expect(CodexHarness.environment(inherited: ["PATH": "/inherited"], loginPath: nil) == ["PATH": "/inherited"])
    }

    @Test func accessIsDecidedOnEveryLaunchForEveryKindOfThread() throws {
        let harness = make(Self.ready, home: try makeScratchDirectory("codex-home"))
        func command(_ agent: Agent, _ tools: [String: String] = [:], model: String? = "openai/gpt-fixture") throws -> [String: String] {
            var launch = AgentHarnessLaunch(model: model, thinking: .high, userHome: "/fixture", socketPath: "/fixture/socket",
                                            instructionsDirectory: URL(fileURLWithPath: "/fixture/instructions"))
            // A parent's grant and keys are never passed on.
            launch.toolEnvironment = tools.merging(["SHEPHERD_CODEX_ACCESS": "full", "OPENAI_API_KEY": "tool",
                                                    "CODEX_HOME": "/elsewhere"]) { $1 }
            let command = try harness.command(for: agent, cwd: "/fixture", launch: launch)
            #expect(command.argv.last == "--codex-rpc")
            #expect(command.env["OPENAI_API_KEY"] == nil && command.env["CODEX_HOME"] == nil)
            return command.env
        }
        func access(_ agent: Agent, _ tools: [String: String] = [:]) throws -> String? {
            try command(agent, tools)["SHEPHERD_CODEX_ACCESS"]
        }
        var agent = Agent(name: "Test", spaceID: SpaceID(), tabID: TabID())
        agent.serviceTier = .fast
        let env = try command(agent, ["SHEPHERD_EXT_GOAL": "1", "SHEPHERD_GOALS_ENABLED": "1"])
        #expect(env["SHEPHERD_CODEX_BINARY"] == "/fixture/bin/codex")
        #expect(env["SHEPHERD_CODEX_MODEL"] == "gpt-fixture")
        #expect(env["SHEPHERD_CODEX_SERVICE_TIER"] == "fast")
        #expect(env["SHEPHERD_HARNESS_ENGINE"] == "codex")
        #expect(env["SHEPHERD_EXT_GOAL"] == "1" && env["SHEPHERD_GOALS_ENABLED"] == "1", "the host runs its goal")
        #expect(try command(agent, model: nil)["SHEPHERD_CODEX_MODEL"] == nil, "Codex picks its own default")
        #expect(try access(agent) == "full")
        #expect(try access(agent) == "full", "a resumed thread has the same access")
        for key in ["SHEPHERD_AUTOMATION", "SHEPHERD_LOOP_STEP"] { #expect(try access(agent, [key: "1"]) == "restricted") }
        agent.startedBy = StartedBy(agentID: AgentID(), agentTitle: "Parent", at: 0, depth: 1, asksFirst: false)
        #expect(try access(agent) == "full")
        agent.startedBy?.asksFirst = true
        #expect(try access(agent) == "restricted")
        agent.startedBy = nil
        agent.coordinatorFor = ProjectID()
        #expect(try access(agent) == "restricted")
        agent.coordinatorFor = nil
        agent.sideChatOf = AgentID()
        #expect(try access(agent) == "readOnly")
        #expect(CodexAccess(value: nil) == .restricted)
        #expect(CodexAccess(value: "everything") == .restricted)
    }

    @Test func onlyFullAccessGetsThePersonsSSHAgent() throws {
        let home = try makeScratchDirectory("codex-connections")
        let proxies = Dictionary(uniqueKeysWithValues: HarnessConnections.proxies.map { ($0, "http://\($0).fixture") })
        func connections(_ agent: Agent, _ shell: [String: String]) throws -> [String: String] {
            let harness = CodexHarness(home: home, discovery: CodexDiscovery(found: Self.ready, connections: shell))
            let launch = AgentHarnessLaunch(model: "openai/gpt-fixture", thinking: nil, userHome: "/fixture", socketPath: "/fixture/socket",
                                            instructionsDirectory: URL(fileURLWithPath: "/fixture/instructions"))
            let env = try harness.command(for: agent, cwd: "/fixture", launch: launch).env
            // What the adapter passes on is what it was given, and a socket added on the way stops there.
            let offered = env.merging(shell) { $1 }
            let child = try CodexConfiguration(environment: env, cwd: "/fixture").childEnvironment(offered)
            let names = HarnessConnections.names(fullAccess: true)
            #expect(child.filter { names.contains($0.key) } == env.filter { names.contains($0.key) })
            return child.filter { names.contains($0.key) }
        }
        let shell = proxies.merging(["SSH_AUTH_SOCK": "/fixture/agent"]) { $1 }
        let agent = Agent(name: "Test", spaceID: SpaceID(), tabID: TabID())
        #expect(try connections(agent, shell) == shell)
        #expect(try connections(agent, [:]) == [:], "absent stays absent")
        var sideChat = agent, started = agent
        sideChat.sideChatOf = AgentID()
        started.startedBy = StartedBy(agentID: AgentID(), agentTitle: "Parent", at: 0, depth: 1, asksFirst: true)
        for restricted in [sideChat, started] { #expect(try connections(restricted, shell) == proxies) }
    }

    @Test func aLookTakesTheLoginShellsProxiesAndSSHAgent() {
        let discovery = CodexDiscovery(runtimes: HarnessRuntimeStore(root: URL(fileURLWithPath: "/nonexistent/codex-offer")), loginPath: { nil })
        let host = ["PATH": "/usr/bin", "SSH_AUTH_SOCK": "/host/agent"]
        #expect(discovery.inherited(host) == host, "nothing has looked yet")
        let shell = ["SSH_AUTH_SOCK": "/login/agent", "HTTPS_PROXY": "http://login.fixture"]
        LoginShell.$suppliedEnvironment.withValue(shell) { _ = discovery.refresh() }
        #expect(discovery.inherited(host) == shell.merging(["PATH": "/usr/bin"]) { $1 })
    }

    @Test func modelsKeepTheEffortsAndTiersShepherdHas() {
        let listing = CodexHarness.listing([
            ["model": "gpt-a", "displayName": "A", "hidden": false, "isDefault": false,
             "supportedReasoningEfforts": [["reasoningEffort": "low"], ["reasoningEffort": "xhigh"], ["reasoningEffort": "ultra"],
                                           ["reasoningEffort": "someday"]],
             "serviceTiers": [["id": "priority"], ["id": "ultrafast"]], "inputModalities": ["text", "image"]],
            ["model": "gpt-hidden", "hidden": true, "isDefault": false],
            ["model": "gpt-b", "hidden": false, "isDefault": true, "supportedReasoningEfforts": [[String: Any]](),
             "serviceTiers": [["id": "ultrafast"]], "inputModalities": ["text"]],
            ["model": "bad id", "hidden": false],
            ["model": "gpt-a", "hidden": false],
        ])
        #expect(listing.models == ["openai/gpt-a", "openai/gpt-b"])
        #expect(listing.defaultModel == "openai/gpt-b")
        #expect(listing.thinkingLevels == ["openai/gpt-a": ["low", "xhigh"], "openai/gpt-b": []])
        #expect(listing.withoutThinking == ["openai/gpt-b"])
        #expect(listing.serviceTiers == ["openai/gpt-a": ["standard", "fast"]])
        #expect(listing.withoutImages == ["openai/gpt-b"])
        #expect(listing.names == ["openai/gpt-a": "A", "openai/gpt-b": "GPT B"])
    }

    @Test func modelsKeepUnknownEffortDistinctFromPlain() {
        let listing = CodexHarness.listing([
            ["model": "future", "supportedReasoningEfforts": [["reasoningEffort": "ultra"]]],
            ["model": "missing"],
            ["model": "plain", "supportedReasoningEfforts": [[String: Any]]()],
            ["model": "mixed", "supportedReasoningEfforts": [["reasoningEffort": "ultra"], ["reasoningEffort": "high"]]],
        ])
        #expect(listing.models == ["openai/future", "openai/missing", "openai/plain", "openai/mixed"])
        #expect(listing.thinkingLevels == ["openai/future": [], "openai/missing": [], "openai/plain": [],
                                          "openai/mixed": ["high"]])
        #expect(listing.withoutThinking == ["openai/plain"])
    }
}
