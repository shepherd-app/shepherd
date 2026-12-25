import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdTestKit
import Testing
@testable import ShepherdSessions

/// Each harness page's setting as the harness is handed it, and that its default hands it nothing new.
@Suite("Harness settings at launch")
struct HarnessSettingsLaunchTests {
    typealias Option = HarnessSettings.Option

    private func thread() -> Agent { Agent(name: "Thread", spaceID: SpaceID(), tabID: TabID()) }

    private func launch(_ model: String, _ options: HarnessSettings.Values) -> AgentHarnessLaunch {
        var launch = AgentHarnessLaunch(model: model, thinking: nil, userHome: "/fixture", socketPath: "/fixture/socket",
                                        instructionsDirectory: URL(fileURLWithPath: "/fixture/instructions"))
        launch.options = options
        return launch
    }

    // MARK: Muse Code

    private func muse(_ options: [String: String], _ agent: Agent? = nil, askedByStarter: Bool = false)
        throws -> (arguments: [String], start: MuseFrame) {
        var launch = launch("meta/spark", ["muse": options])
        launch.askedByStarter = askedByStarter
        let fixture = MuseAdapterTests.Fixture()
        let bridge = try fixture.open(MuseHarness.settingsEnvironment(for: agent ?? thread(), environment: [:], launch: launch))
        return (bridge.configuration.arguments, try fixture.params("session/start"))
    }

    @Test func museIsToldNotToShareAndNothingElse() throws {
        let plain = try muse([:])
        #expect(plain.arguments == ["serve", "--contributor-mode", "off"])
        #expect(plain.start["approvalMode"] as? String == "allowAll")
        #expect(plain.start["permissionProfile"] as? String == ":unrestricted")
    }

    @Test(arguments: [
        (Option.shareForTraining, "on", ["serve", "--contributor-mode", "on"]),
        (Option.webAccess, "off", ["serve", "--contributor-mode", "off", "-c", #"tools.web_search.mode="off""#]),
        (Option.usageData, "off", ["serve", "--contributor-mode", "off", "-c", "telemetry.enabled=false"]),
    ])
    func eachMuseSwitchReachesItsArguments(option: String, value: String, arguments: [String]) throws {
        #expect(try muse([option: value]).arguments == arguments)
    }

    @Test func askingMuseAsksThePersonAndLeavesThreadsThatAlreadyAskAlone() throws {
        let on = [Option.askFirst: "on"]
        let asking = try muse(on).start
        #expect(asking["approvalMode"] as? String == "promptUnmatched")
        #expect(asking["permissionProfile"] as? String == ":ask-me")

        var unattended = thread()
        unattended.automationOrigin = AutomationOrigin(automationID: AutomationID())
        for options in [[:], on] {
            let start = try muse(options, unattended).start
            #expect(start["approvalMode"] as? String == "promptUnmatched" && start["permissionProfile"] == nil)
        }
        var started = thread()
        started.startedBy = StartedBy(agentID: AgentID(), agentTitle: "Lead", at: 1, depth: 1, asksFirst: true)
        #expect(try muse(on, started, askedByStarter: true).start["permissionProfile"] as? String == ":ask-me")
    }

    /// A Muse thread started by an asking Codex or Antigravity thread asks the person, Muse's own switch off.
    @Test(arguments: ["codex", "antigravity"])
    func aMuseThreadStartedByAnotherHarnesssAskingThreadAsksThePerson(harness: String) throws {
        var started = thread()
        started.startedBy = StartedBy(agentID: AgentID(), agentTitle: "Lead", at: 1, depth: 1, asksFirst: true)
        var chosen = launch("meta/spark", [harness: [Option.askFirst: "on"]])
        chosen.askedByStarter = true
        let fixture = MuseAdapterTests.Fixture()
        _ = try fixture.open(MuseHarness.settingsEnvironment(for: started, environment: [:], launch: chosen))
        #expect(try fixture.params("session/start")["permissionProfile"] as? String == ":ask-me")
        // With every switch off, such a thread starts as it always did.
        #expect(try muse([:], started, askedByStarter: true).start["permissionProfile"] == nil)
    }

    /// A helper asks nothing (the host stops one at its first question): the switch only takes its full access.
    @Test func aMuseHelperNeverAsksThePerson() throws {
        var env = MuseConfiguration.optionEnvironment(["muse": [Option.askFirst: "on"]], asks: true)
        env.merge(["SHEPHERD_MUSE_HOME": "/fixture/home", "SHEPHERD_MUSE_BINARY": "/fixture/muse", "SHEPHERD_MUSE_SESSION": "fixture",
                   "SHEPHERD_MUSE_MODEL": "fixture", "SHEPHERD_MUSE_CHILD_DIR": "/fixture/child"]) { $1 }
        let helper = try MuseConfiguration(environment: env)
        #expect(!helper.asksPerson && !helper.fullAccess)
    }

    /// A running Pi thread's helpers take the pages as they are now: the file is rewritten at each change.
    @Test func adapterHelpersSettingsAreRewrittenAsThePagesChange() throws {
        let home = PiSetup(engine: pi.engine, home: try makeScratchDirectory("helper-options").appendingPathComponent("pi")).files
        func written(_ options: HarnessSettings.Values) throws -> [String: [String: String]] {
            try ChildLauncher.writeOptions(options, in: home)
            return try JSONDecoder().decode([String: [String: String]].self, from: Data(contentsOf: ChildLauncher.optionsFile(in: home)))
        }
        let chosen = try written(["muse": [Option.shareForTraining: "on", Option.askFirst: "on"], "codex": [Option.memory: "on"]])
        #expect(chosen == ["muse": ["SHEPHERD_MUSE_SHARE": "1"], "codex": ["SHEPHERD_CODEX_OPTIONS": #"{"memory":"on"}"#]])
        #expect(try written([:]) == ["muse": [:], "codex": [:]])
    }

    /// Codex is handed its share of one model's window as a thread starts, and the card says so.
    @Test func codexsContextCardSaysAModelChangeNeedsARestart() {
        let footnotes = { (harness: String) in HarnessSettings.sections(of: harness, in: [.context]).first?.footnote }
        #expect(footnotes("codex") == "Applies after the thread restarts. Restart again after changing models.")
        #expect(footnotes("antigravity") == "Applies after the thread restarts.")
    }

    @Test func onlyTheSwitchMakesAStartedThreadAskThePerson() {
        var lead = thread(), child = thread(), unwatched = thread()
        unwatched.automationOrigin = AutomationOrigin(automationID: AutomationID())
        child.startedBy = StartedBy(agentID: lead.id, agentTitle: "Lead", at: 1, depth: 1, asksFirst: true)
        var state = ShepherdState()
        state.agents = [lead, child, unwatched]
        #expect(SessionServer.askedByStarter(child, in: state))
        #expect(!SessionServer.askedByStarter(lead, in: state))
        lead.automationOrigin = unwatched.automationOrigin
        state.agents = [lead, child]
        #expect(!SessionServer.askedByStarter(child, in: state), "a loop's thread's thread stays as it was")
    }

    // MARK: Codex

    private func codex(_ options: [String: String], home: URL, agent: Agent? = nil) throws
        -> (configuration: CodexConfiguration, env: [String: String]) {
        let ready = CodexInstallation.Status.ready(version: "0.154.0", binary: URL(fileURLWithPath: "/fixture/bin/codex"))
        let harness = CodexHarness(home: home, discovery: CodexDiscovery(found: ready))
        let env = try harness.command(for: agent ?? thread(), cwd: "/fixture", launch: launch("openai/gpt-fixture", ["codex": options])).env
        return (try CodexConfiguration(environment: env, cwd: "/fixture"), env)
    }

    @Test func codexIsHandedNothingNewByDefault() throws {
        let home = try makeScratchDirectory("codex-options")
        let plain = try codex([:], home: home)
        #expect(plain.env["SHEPHERD_CODEX_OPTIONS"] == nil)
        #expect(plain.env["SHEPHERD_CODEX_ACCESS"] == "full")
        #expect(plain.configuration.chosenConfig.isEmpty && !plain.configuration.memory)
        #expect(!plain.configuration.launchArguments.contains("analytics.enabled=false"))
    }

    @Test(arguments: [(Option.answerStyle, "high", "model_verbosity"), (Option.thinkingSummaries, "none", "model_reasoning_summary"),
                      (Option.webAccess, "disabled", "web_search")])
    func aCodexChoiceReachesItsThreadConfig(option: String, value: String, key: String) throws {
        let config = try codex([option: value], home: makeScratchDirectory("codex-options")).configuration.chosenConfig
        #expect(config as? [String: String] == [key: value])
    }

    @Test func codexCompactsAtAShareOfItsOwnModelsWindow() throws {
        let home = try makeScratchDirectory("codex-window")
        let share = [Option.compactAt: "70"]
        var unlisted = try codex(share, home: home).configuration
        unlisted.bundledModels = { nil }
        #expect(unlisted.chosenConfig.isEmpty, "no list names the model")
        unlisted.bundledModels = { Data(#"{"models":[{"slug":"gpt-fixture","context_window":200000}]}"#.utf8) }
        #expect(unlisted.chosenConfig["model_auto_compact_token_limit"] as? Int == 140_000, "the binary's own list")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try Data(#"{"models":[{"slug":"gpt-other","context_window":1000},{"slug":"gpt-fixture","context_window":272000}]}"#.utf8)
            .write(to: home.appendingPathComponent("models_cache.json"))
        var listed = try codex(share, home: home).configuration
        listed.bundledModels = { Data(#"{"models":[{"slug":"gpt-fixture","context_window":200000}]}"#.utf8) }
        #expect(listed.chosenConfig["model_auto_compact_token_limit"] as? Int == 190_400, "the kept list comes first")
    }

    @Test func codexMemoryUsageAndAskingReachIt() throws {
        let home = try makeScratchDirectory("codex-switches")
        let chosen = [Option.memory: "on", Option.usageData: "off", Option.askFirst: "on"]
        let thread = try codex(chosen, home: home).configuration
        #expect(thread.memory)
        #expect(thread.launchArguments.contains("analytics.enabled=false"))
        #expect(thread.access == .restricted && thread.sandbox == "workspace-write" && thread.approvalPolicy as? String == "on-request")
        var side = self.thread()
        side.sideChatOf = AgentID()
        let chat = try codex(chosen, home: home, agent: side).configuration
        #expect(chat.access == .readOnly && !chat.memory)
    }

    // MARK: Antigravity

    private func antigravity(_ options: [String: String], home: URL) throws
        -> (configuration: AntigravityConfiguration, child: [String: String]) {
        let ready = AntigravityInstallation.Status.ready(version: "1.2.3", binary: URL(fileURLWithPath: "/fixture/bin/agy"))
        let harness = AntigravityHarness(home: home, discovery: AntigravityDiscovery(found: ready))
        let env = try harness.command(for: thread(), cwd: "/fixture", launch: launch("google/gemini-fixture", ["antigravity": options])).env
        let configuration = try AntigravityConfiguration(environment: env, cwd: "/fixture")
        return (configuration, configuration.childEnvironment(env.merging(["AGY_CLI_AUTO_COMPACT_OVERRIDE": "5%"]) { $1 }))
    }

    @Test func antigravityTakesItsShareAndAsksOnlyWhenTold() throws {
        let home = try makeScratchDirectory("agy-options")
        let plain = try antigravity([:], home: home)
        #expect(plain.child["AGY_CLI_AUTO_COMPACT_OVERRIDE"] == nil, "the person's own shell never sets it")
        #expect(plain.configuration.arguments == ["acp", "--dangerously-skip-permissions"])
        let chosen = try antigravity([Option.compactAt: "80", Option.askFirst: "on"], home: home)
        #expect(chosen.child["AGY_CLI_AUTO_COMPACT_OVERRIDE"] == "80%")
        #expect(chosen.configuration.arguments == ["acp"])
    }

    // MARK: Claude Code

    private struct NoKey: ClaudeAPIKeyStore {
        func read() -> String? { nil }
        func write(_ value: String?) throws {}
    }

    @Test func claudeKeepsItsSettingsInItsOwnHomeAndReportsUnlessTurnedOff() throws {
        let root = try makeScratchDirectory("claude-options")
        let harness = ClaudeHarness(support: root)
        let home = root.appendingPathComponent("ClaudeCode")
        let account = ClaudeAccount(executable: root.appendingPathComponent("claude"), root: home, keys: NoKey())
        func launched(_ options: [String: String]) throws -> [String: String] {
            _ = try harness.command(for: thread(), cwd: root.path, launch: launch("anthropic/sonnet", ["claude": options]),
                                    executable: root.appendingPathComponent("claude"), environment: ["HOME": home.path])
            return try account.isolatedEnvironment()
        }
        let plain = try launched([:])
        #expect(plain["DISABLE_TELEMETRY"] == nil && plain["DISABLE_ERROR_REPORTING"] == nil)
        #expect(ClaudeOptions.read(root: home) == ClaudeOptions())
        let off = try launched([Option.usageData: "off"])
        #expect(off["DISABLE_TELEMETRY"] == "1" && off["DISABLE_ERROR_REPORTING"] == "1")
        #expect(try launched([:])["DISABLE_TELEMETRY"] == nil)
    }

    // MARK: Pi

    private let pi = PiSetup(engine: PiEngine(command: ["/tmp/pi-engine"], packageDirectory: nil, version: nil, node: .onPath("node")),
                             home: URL(fileURLWithPath: "/tmp/agent-launch/pi"))

    @Test func piTakesACommandLimitOnlyWhenChosen() throws {
        func env(_ options: [String: String]) throws -> [String: String] {
            var settings = AgentLaunchSettings()
            settings.harnessOptions = ["pi": options]
            return try AgentLaunch.rpcCommand(for: thread(), cwd: "/tmp/project", pi: pi, settings: settings, sessionIsFresh: true,
                                              mcp: { nil }).env
        }
        #expect(try env([:])["SHEPHERD_COMMAND_LIMIT_SECONDS"] == nil)
        #expect(try env([Option.commandTimeLimit: "1200"])["SHEPHERD_COMMAND_LIMIT_SECONDS"] == nil)
        #expect(try env([Option.commandTimeLimit: "3600"])["SHEPHERD_COMMAND_LIMIT_SECONDS"] == "3600")
    }

    @Test func piAnswerStyleIsAFileOnlyWhileOneIsChosen() throws {
        let home = PiSetup(engine: pi.engine, home: try makeScratchDirectory("answer-style").appendingPathComponent("pi")).files
        let file = AnswerStyleExtension.file(in: home)
        try AnswerStyleExtension.write([:], in: home)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        try AnswerStyleExtension.write(["pi": [Option.answerStyle: "high"]], in: home)
        #expect(try String(contentsOf: file, encoding: .utf8) == #"{"verbosity":"high"}"#)
        try AnswerStyleExtension.write([:], in: home)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }
}
