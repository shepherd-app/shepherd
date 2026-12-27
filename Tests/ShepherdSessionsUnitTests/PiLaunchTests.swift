import Foundation
import ShepherdCore
import ShepherdProtocol
import Testing
@testable import ShepherdSessions

/// Every line Shepherd starts its pi (or the node beside it) with, pinned: `PiLaunch` is the only
/// place that names either, and every pi line execs the launcher in Shepherd's pi home.
@Suite("pi launch lines")
struct PiLaunchTests {
    static let app = "/Applications/Shepherd.app/Contents"
    static let engine = PiEngine(command: ["\(app)/Helpers/node", "\(app)/Resources/pi-engine/dist/bundle/cli.js"],
                                 packageDirectory: "\(app)/Resources/pi-engine", version: "1.0.0",
                                 node: .executable("\(app)/Helpers/node"))
    /// Shepherd's pi home, in a support folder with a space in it.
    static let home = PiHome(directory: URL(fileURLWithPath: "/Users/me/Library/Application Support/Shepherd/pi", isDirectory: true),
                             engine: engine, userHome: "/Users/me")
    static let launcher = "'/Users/me/Library/Application Support/Shepherd/pi/bin/pi'"
    static let sessions = "/Users/me/Library/Application Support/Shepherd/pi/sessions"

    static let cwd = "/Users/me/My Project/it's"
    static let status = "/Users/me/Library/Application Support/Shepherd/shepherd-status.ts"
    static let panes = "/Users/me/Library/Application Support/Shepherd/shepherd-panes.ts"
    /// What a line running Shepherd's own node after a login shell drops first: the user's own
    /// `NODE_EXTRA_CA_CERTS`, else `home`'s keychain export when it isn't empty.
    static let clearing = "_shepherd_ca=${NODE_EXTRA_CA_CERTS-}; unset -m 'PI_*' 'JITI_*' 'NODE_*' 'OPENSSL_CONF'; "
        + "if [[ -n $_shepherd_ca ]]; then export NODE_EXTRA_CA_CERTS=$_shepherd_ca; "
        + "elif [[ -s '/Users/me/Library/Application Support/Shepherd/pi/keychain-certificates.pem' ]]; then "
        + "export NODE_EXTRA_CA_CERTS='/Users/me/Library/Application Support/Shepherd/pi/keychain-certificates.pem'; fi; unset _shepherd_ca; "

    struct Row: CustomTestStringConvertible, Sendable {
        let name: String
        let line: PiLaunch.Line
        let script: String
        var positional: [String] = []

        var testDescription: String { name }
    }

    static let rows: [Row] = [
        Row(name: "a fresh agent, with its model, thinking level and extensions",
            line: try! PiLaunch.agent(home: home, cwd: cwd, sessionID: "s-1", model: "anthropic/claude-sonnet-4-5", thinking: "high",
                                      extensions: [status, panes]),
            script: #"cd -- '/Users/me/My Project/it'"'"'s' && exec "# + launcher
                + #" --mode rpc --session-dir '/Users/me/Library/Application Support/Shepherd/pi/sessions/--Users-me-My Project-it'"'"'s--'"#
                + #" --session-id 's-1' --approve --model 'anthropic/claude-sonnet-4-5' --thinking 'high'"#
                + #" -e '/Users/me/Library/Application Support/Shepherd/shepherd-status.ts' -e '/Users/me/Library/Application Support/Shepherd/shepherd-panes.ts'"#),
        Row(name: "a resumed agent",
            line: try! PiLaunch.agent(home: home, cwd: "/repo", sessionID: "it's", model: nil, thinking: nil, extensions: [status]),
            script: #"cd -- '/repo' && exec "# + launcher + #" --mode rpc --session-dir '\#(sessions)/--repo--' --session-id 'it'"'"'s' --approve"#
                + #" -e '/Users/me/Library/Application Support/Shepherd/shepherd-status.ts'"#),
        Row(name: "an agent in the home folder, whose project folder is the user's own pi, trusts no project code",
            line: try! PiLaunch.agent(home: home, cwd: "/Users/me", sessionID: "s", model: nil, thinking: nil, extensions: [],
                                      untrustedProject: true),
            script: #"cd -- '/Users/me' && exec "# + launcher + #" --mode rpc --session-dir '\#(sessions)/--Users-me--' --session-id 's' --no-approve"#),
        Row(name: "a coordinator loads no project files, but the person's own skills and prompt templates",
            line: try! PiLaunch.agent(home: home, cwd: "/repo", sessionID: "s", model: nil, thinking: nil, extensions: [],
                                      coordinator: true),
            script: #"cd -- '/repo' && exec "# + launcher + #" --mode rpc --session-dir '\#(sessions)/--repo--' --session-id 's' --no-approve"#
                + " --no-builtin-tools --no-extensions --no-context-files"),
        Row(name: "a side chat (/btw) reads and searches, and nothing else: no other tool, and no MCP",
            line: try! PiLaunch.agent(home: home, cwd: "/repo", sessionID: "s", model: nil, thinking: nil, extensions: [status],
                                      readOnly: true),
            script: #"cd -- '/repo' && exec "# + launcher + #" --mode rpc --session-dir '\#(sessions)/--repo--' --session-id 's' --approve"#
                + " --tools read,grep,find,ls --no-mcp"
                + #" -e '/Users/me/Library/Application Support/Shepherd/shepherd-status.ts'"#),
        Row(name: "a cwd with a colon and a backslash, named as pi names its folder",
            line: try! PiLaunch.agent(home: home, cwd: #"/w/a:b\c"#, sessionID: "s", model: nil, thinking: "low", extensions: []),
            script: #"cd -- '/w/a:b\c' && exec "# + launcher + #" --mode rpc --session-dir '\#(sessions)/--w-a-b-c--' --session-id 's' --approve --thinking 'low'"#),
        Row(name: "the model catalog, from inside the home",
            line: PiLaunch.listModels(home: home),
            script: "cd -- '/Users/me/Library/Application Support/Shepherd/pi' && exec \(launcher)"
                + " --mode rpc --no-session --no-tools --no-skills --no-prompt-templates --no-themes --no-context-files --no-approve"),
        Row(name: "pi.dev's catalog overlay refresh, from inside the home",
            line: PiLaunch.refreshModels(home: home),
            script: "cd -- '/Users/me/Library/Application Support/Shepherd/pi' && exec \(launcher) update --models"),
        Row(name: "a PR description or commit message draft",
            line: PiLaunch.draft(home: home, model: "anthropic/claude-haiku-4-5", prompt: "Summarise it's change"),
            script: "exec \(launcher)"
                + #" --print --no-session --no-tools --no-extensions --no-skills --no-prompt-templates --no-themes --no-context-files --no-approve --thinking low --model 'anthropic/claude-haiku-4-5' -- 'Summarise it'"'"'s change'"#),
        Row(name: "a one-shot draft that keeps its prompt out of the arguments",
            line: PiLaunch.draft(home: home, model: "anthropic/claude-haiku-4-5", promptFile: URL(fileURLWithPath: "/tmp/it's")),
            script: "exec \(launcher)"
                + #" --print --no-session --no-tools --no-extensions --no-skills --no-prompt-templates --no-themes --no-context-files --no-approve --thinking low --model 'anthropic/claude-haiku-4-5' < '/tmp/it'"'"'s'"#),
        Row(name: "a start Shepherd refuses",
            line: PiLaunch.refused(PiHomeProblem("the homes overlap")),
            script: #"print -r -u2 -- 'Shepherd won'"'"'t start pi: the homes overlap'; exit 78"#),
        Row(name: "pi's own MCP status and tool list, from inside the home",
            line: PiLaunch.mcp(home: home, arguments: ["list", "--json"]),
            script: "cd -- '/Users/me/Library/Application Support/Shepherd/pi' && exec \(launcher) mcp 'list' '--json'"),
        Row(name: "pi's own MCP sign-in, for a server whose name needs quoting",
            line: PiLaunch.mcp(home: home, arguments: ["login", "it's", "--timeout", "300"]),
            script: "cd -- '/Users/me/Library/Application Support/Shepherd/pi' && exec \(launcher) mcp 'login' 'it'\"'\"'s' '--timeout' '300'"),
        Row(name: "pi's MCP sign-in for a remote client, through its openUrl option, with the launcher's pins",
            line: PiLaunch.mcpLogin(home: home, script: "/s/shepherd-mcp-login.mjs", server: "linear", timeout: 300)!,
            script: clearing + "export PI_CODING_AGENT_DIR='/Users/me/Library/Application Support/Shepherd/pi'; "
                + "export PI_PACKAGE_DIR='\(app)/Resources/pi-engine'; export PI_OFFLINE='1'; export PI_SKIP_VERSION_CHECK='1'; export PI_TELEMETRY='0'; "
                + "cd -- '/Users/me/Library/Application Support/Shepherd/pi' && exec '\(app)/Helpers/node' \"$0\" \"$1\" \"$2\" \"$3\" \"$4\"",
            positional: ["/s/shepherd-mcp-login.mjs", "\(app)/Resources/pi-engine/dist/extensions/mcp/cli.js",
                         "/Users/me/Library/Application Support/Shepherd/pi", "linear", "300"]),
    ]

    @Test(arguments: rows)
    func everyLaunchLineIsPinned(_ row: Row) {
        #expect(row.line.script == row.script)
        #expect(row.line.positional == row.positional)
        #expect(row.line.argv == ["/bin/zsh", "-l", "-c", row.script] + row.positional)
    }

    @Test(arguments: ["", "pi:anthropic/mini", "anthropic/mini", "kestrel:anthropic/mini", "kestrel:openai/mini"])
    func kestrelTitlesUseTheThreadOnlyForAutomaticOrTheirOwnProvider(_ setting: String) throws {
        let features = KestrelFeatures(agentID: AgentID(), sessionID: "test", cwd: "/fixture", environment: [
            "SHEPHERD_NEEDS_NAME": "1", "SHEPHERD_MODEL": "anthropic/large", "SHEPHERD_TEXT_GENERATION_MODELS": setting,
        ], userHome: "/fixture", stateDirectory: URL(fileURLWithPath: "/fixture"), queue: DispatchQueue(label: "fixture"))
        let namer = try #require(features.namer)
        var external: TextGeneration?
        namer.generateExternal = { choice, _, finish in external = choice; finish(nil) }
        namer.opening("Fix a badge")
        if setting.isEmpty || setting == "kestrel:anthropic/mini" {
            #expect(external == nil)
        } else {
            let picked = try #require(external)
            #expect(picked.engine == (setting.hasPrefix("kestrel:") ? .kestrel : .pi))
            #expect(picked.model == (setting.hasPrefix("kestrel:") ? "openai/mini" : "anthropic/mini"))
        }
    }

    @Test(arguments: ["kestrel", "muse", "antigravity"])
    func hookProposalsOfferOnlyTheEventsTheHarnessRuns(_ harness: String) throws {
        let features = KestrelFeatures(agentID: AgentID(), sessionID: "test", cwd: "/fixture", environment: [
            "SHEPHERD_HARNESS_ENGINE": harness, HooksExtension.environmentKey: "/fixture/hooks",
        ], userHome: "/fixture", stateDirectory: URL(fileURLWithPath: "/fixture"), queue: DispatchQueue(label: "fixture"))
        let tool = try #require(features.tools.first { $0.name == "hook_propose" })
        let choices = try #require(tool.parameters["properties"]?["event"]?["enum"]?.arrayValue)
        let events = choices.compactMap(\.stringValue)
        #expect(events.contains("SessionStart"))
        #expect(events.contains("PreToolUse") == (harness != "antigravity"))
        #expect(events.contains("Stop"))
    }

    @Test(arguments: [("antigravity", "Antigravity")])
    func aRefusedHookProposalNamesTheThreadsOwnHarness(_ harness: String, _ name: String) throws {
        let features = KestrelFeatures(agentID: AgentID(), sessionID: "test", cwd: "/fixture", environment: [
            "SHEPHERD_HARNESS_ENGINE": harness, HooksExtension.environmentKey: "/fixture/hooks",
        ], userHome: "/fixture", stateDirectory: URL(fileURLWithPath: "/fixture"), queue: DispatchQueue(label: "fixture"))
        var answers = [String]()
        try #require(features.hooks).propose(id: "call", arguments: .object(["event": .string("PreToolUse"), "command": .string("true")])) { text, _ in
            answers.append(text)
        }
        #expect(answers == ["PreToolUse hooks don’t run on \(name), so none was tested or added."])
    }

    /// Its card waits on the person, so a script's time limit must not apply to it.
    @Test func aHookProposalIsNeverDeferredToAScript() throws {
        let features = KestrelFeatures(agentID: AgentID(), sessionID: "test", cwd: "/fixture", environment: [
            "SHEPHERD_DEFER_TOOLS": "1", HooksExtension.environmentKey: "/fixture/hooks",
        ], userHome: "/fixture", stateDirectory: URL(fileURLWithPath: "/fixture"), queue: DispatchQueue(label: "fixture"))
        let tool = try #require(features.offered(features.tools).first { $0.name == "hook_propose" })
        #expect(tool.codemode != true)
    }

    @Test(arguments: [("muse", nil, 1), ("codex", nil, 1), ("antigravity", true, 0)] as [(String, Bool?, Int)])
    func anAdapterThreadAdoptedWithNoGatesIsNamedFromItsMessage(_ harness: String, _ gated: Bool?, _ names: Int) throws {
        let features = KestrelFeatures(agentID: AgentID(), sessionID: "test", cwd: "/fixture", environment: [
            "SHEPHERD_HARNESS_ENGINE": harness, "SHEPHERD_NEEDS_NAME": "1", "SHEPHERD_TEXT_GENERATION_MODELS": "pi:anthropic/mini",
        ], userHome: "/fixture", stateDirectory: URL(fileURLWithPath: "/fixture"), queue: DispatchQueue(label: "fixture"))
        var asked = 0
        try #require(features.namer).generateExternal = { _, _, finish in asked += 1; finish(nil) }
        var saved = features.handoff
        saved.gated = gated
        features.adopt(saved)
        features.observe(.messageEnd(message: RPCMessage(role: "user", content: [.text("Fix a badge")])))
        #expect(asked == names)
        #expect(features.handoff.gated == (gated == true))
    }

    @Test func aLeadingSkillNamesTheThreadButACommandDoesNot() throws {
        let features = KestrelFeatures(agentID: AgentID(), sessionID: "test", cwd: "/fixture", environment: [
            "SHEPHERD_HARNESS_ENGINE": "muse", "SHEPHERD_NEEDS_NAME": "1", "SHEPHERD_TEXT_GENERATION_MODELS": "pi:anthropic/mini",
        ], userHome: "/fixture", stateDirectory: URL(fileURLWithPath: "/fixture"), queue: DispatchQueue(label: "fixture"))
        let namer = try #require(features.namer)
        var tasks: [String] = []
        var names: [String] = []
        namer.generateExternal = { _, task, finish in tasks.append(task); finish("Fix sidebar badge") }
        features.onName = { name, _ in names.append(name) }
        let opening = "/skill:review\nFix a badge"
        for text in ["/help", opening, "Continue"] {
            features.handle(kind: "input_gate", id: text, fields: .object(["text": .string(text)]))
        }
        #expect(tasks.count == 1)
        #expect(tasks.first?.contains(opening) == true)
        #expect(names == ["Fix sidebar badge"])
    }

    @Test func aMuseThreadIsNamedFromItsFirstPrompt() throws {
        let features = KestrelFeatures(agentID: AgentID(), sessionID: "test", cwd: "/fixture", environment: [
            "SHEPHERD_HARNESS_ENGINE": "muse", "SHEPHERD_NEEDS_NAME": "1", "SHEPHERD_TEXT_GENERATION_MODELS": "pi:anthropic/mini",
        ], userHome: "/fixture", stateDirectory: URL(fileURLWithPath: "/fixture"), queue: DispatchQueue(label: "fixture"))
        var asked = 0
        let namer = try #require(features.namer)
        namer.generateExternal = { _, _, finish in asked += 1; finish(nil) }
        #expect(!features.intercept(.prompt(message: "Fix a badge"), answer: { _ in }), "the prompt still goes to Muse Code")
        #expect(asked == 0, "a prompt no hook has passed names nothing")
        features.handle(kind: "input_gate", id: "first", fields: .object(["text": .string("Fix a badge")]))
        features.observe(.messageEnd(message: RPCMessage(role: "user", content: [.text("Fix a badge"), .image(mimeType: "image/png", data: "iVBORw==")])))
        features.handle(kind: "input_gate", id: "second", fields: .object(["text": .string("Then the tests")]))
        #expect(asked == 1)
    }

    /// A draft runs on the text generation model from Settings; Automatic takes the first of the
    /// environment's list (the namer's), else Haiku. The picked model is the one on the line.
    @Test func textGenerationSelection() throws {
        let env = ["SHEPHERD_TEXT_GENERATION_MODELS": "cheap/mini,other/model"]
        #expect(TextGeneration("") == nil)
        #expect(LoginShell.draftModel("", environment: [:]) == "anthropic/claude-haiku-4-5")
        #expect(LoginShell.draftModel("", environment: env) == "cheap/mini")
        for setting in ["pi:provider/vendor/model:free", "provider/vendor/model:free"] {
            let choice = try #require(TextGeneration(LoginShell.draftModel(setting, environment: env)))
            #expect(choice.engine == .pi && choice.model == "provider/vendor/model:free")
        }
        let native = try #require(TextGeneration("kestrel:openai-codex/mini"))
        #expect(native.engine == .kestrel && native.model == "openai-codex/mini")
    }
}
