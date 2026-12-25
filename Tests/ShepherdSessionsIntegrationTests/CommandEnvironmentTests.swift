import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdTestKit
import ShepherdTestSupport
import Testing
@testable import ShepherdSessions

/// What every harness's thread commands must get. Made-up homes, keys and agents throughout; each harness's environment is
/// built by its own code, and the command runs in the shell that harness would start.
@Suite("Thread command environments")
struct CommandEnvironmentTests {
    enum Harness: String, CaseIterable { case pi, kestrel, claude, codex, muse, antigravity }

    private struct StoredKey: ClaudeAPIKeyStore {
        func read() -> String? { "stored-by-shepherd" }
        func write(_ key: String?) throws {}
    }

    /// A home whose `.zshrc` sets what a terminal would have, beside Shepherd's support folder.
    private struct PersonHome {
        let dir: URL
        var home: URL { dir.appendingPathComponent("person", isDirectory: true) }
        /// Spaces and a quote, as paths can have.
        var support: URL { dir.appendingPathComponent("Application Support (Dev)/it's", isDirectory: true) }
        /// What Shepherd was started with: less than the person's terminal has.
        var host: [String: String] {
            ["HOME": home.path, "PATH": "/usr/bin:/bin", "SHELL": "/bin/zsh", "TMPDIR": dir.path, "USER": "fixture"]
        }

        init(_ dir: URL) throws {
            self.dir = dir
            try write("""
            export PATH="$HOME/tools:$PATH"
            export XDG_CONFIG_HOME="$HOME/settings"
            export FIXTURE_EXPORT="two words and 'quotes'"
            export SSH_AUTH_SOCK=/fixture/agent.sock
            export ANTHROPIC_API_KEY=their-own-key
            echo noise
            """, to: ".zshrc")
            try write("[user]\n\tname = Fixture Person\n", to: ".gitconfig")
            try write("fixture", to: "settings/gh/hosts.yml")
            try write("#!/bin/sh\necho found\n", to: "tools/fixture-tool")
            try FileManager.default.setAttributes([.posixPermissions: 0o755],
                                                  ofItemAtPath: home.appendingPathComponent("tools/fixture-tool").path)
            try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        }

        private func write(_ text: String, to name: String) throws {
            let url = home.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }

        /// Read as Shepherd reads it, from their interactive shell.
        func shell() throws -> [String: String] {
            try #require(LoginShell.readInteractiveEnvironment(shell: "/bin/zsh", environment: host))
        }
    }

    private static let command = """
    fixture-tool; echo "$HOME"; echo "$XDG_CONFIG_HOME"; echo "$FIXTURE_EXPORT"; echo "$SSH_AUTH_SOCK"
    echo "$ANTHROPIC_API_KEY"; git config --global user.name; test -f "$XDG_CONFIG_HOME/gh/hosts.yml" && echo gh
    echo "${CLAUDE_CONFIG_DIR-}|${CODEX_HOME-}|${MUSE_HOME-}"
    """

    private let scratch = ScratchDirectories()

    private func expected(_ person: PersonHome, folders: String) -> [String] {
        ["found", person.home.path, person.home.path + "/settings", "two words and 'quotes'", "/fixture/agent.sock",
         "their-own-key", "Fixture Person", "gh", folders]
    }

    private func run(_ argv: [String], _ environment: [String: String]) throws -> [String] {
        let result = try BoundedCommand.run(argv, environment: environment, timeout: 30)
        #expect(result.status == 0, "\(String(decoding: result.errors, as: UTF8.self))")
        return String(decoding: result.output, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
            .dropLast().map(String.init)
    }

    /// The process environment a harness gives the shells it starts, and those shells' command lines.
    private func shells(_ harness: Harness, _ person: PersonHome, _ commands: [String: String]) throws
        -> (folders: String, environment: [String: String], argv: [[String]]) {
        let support = person.support
        let loginShells = [["/bin/zsh", "-c", Self.command], ["/bin/zsh", "-l", "-c", Self.command],
                           ["/bin/bash", "-c", Self.command], ["/bin/bash", "-l", "-c", Self.command]]
        let shepherd = { (name: String) in support.appendingPathComponent(name, isDirectory: true) }
        switch harness {
        case .pi:
            let home = PiHome(directory: shepherd("pi"), engine: PiEngine(command: ["/nonexistent/pi"], packageDirectory: nil,
                                                                          version: nil, node: .onPath("node")))
            try FileManager.default.createDirectory(at: home.directory, withIntermediateDirectories: true)
            try Data(home.restoreEnvScript.utf8).write(to: home.restoreEnv)
            let script = home.shellCommandPrefix + "\n" + Self.command
            return ("||", person.host.merging(commands) { $1 }, [["/bin/bash", "-c", script], ["/bin/zsh", "-c", script]])
        case .kestrel:
            // Kestrel's own line: a login shell starts it, and it runs commands in `$SHELL -lc`.
            let start = KestrelLaunch.commandStartup(commands)
            return ("||", person.host.merging(commands) { $1 },
                    [["/bin/zsh", "-c", start + "exec /bin/zsh -l -c " + shellQuoted(Self.command)],
                     ["/bin/zsh", "-c", start + "exec /bin/bash -c " + shellQuoted(Self.command)]])
        case .claude:
            let root = shepherd("ClaudeCode")
            var launch = person.host
            launch["HOME"] = root.path
            launch.merge(commands) { $1 }
            let cli = person.dir.appendingPathComponent("claude")
            try PiHome.write(Data("#!/bin/sh\n".utf8), to: cli, mode: 0o700)
            let claudePerson = ClaudePerson(home: person.home, shell: launch)
            let account = ClaudeAccount(executable: cli, root: root, keys: StoredKey(), person: { claudePerson },
                                        temporary: person.dir.appendingPathComponent("tmp"))
            let environment = try account.threadEnvironment()
            // What Claude Code itself holds is unchanged: the stored key and its private home.
            #expect(environment["ANTHROPIC_API_KEY"] == "stored-by-shepherd")
            #expect(environment["HOME"] == root.path)
            #expect(environment["PATH"]?.hasPrefix(person.home.path + "/tools:") == true)
            let prefix = try #require(environment["CLAUDE_CODE_SHELL_PREFIX"])
            return (root.appendingPathComponent("config").path + "||", environment, [[prefix, Self.command]])
        case .codex:
            let home = shepherd("codex")
            var launch = CodexHarness.processEnvironment(inherited: person.host, loginPath: nil, home: home, fullAccess: true)
            launch.merge(commands) { $1 }
            launch.merge(["SHEPHERD_CODEX_BINARY": "/fixture/codex", "SHEPHERD_CODEX_HOME": home.path,
                          "SHEPHERD_CODEX_SESSION": "fixture", "SHEPHERD_CODEX_ACCESS": "full"]) { $1 }
            let environment = try CodexConfiguration(environment: launch, cwd: person.dir.path).childEnvironment(launch)
            return ("|\(home.path)|", environment, loginShells)
        case .muse:
            let home = shepherd("muse")
            var launch = MuseHarness.environment(home: home, inherited: person.host)
            launch.merge(MuseHarness.commandAccess(commands)) { $1 }
            launch.merge(["SHEPHERD_MUSE_BINARY": "/fixture/muse", "SHEPHERD_MUSE_HOME": home.path, "SHEPHERD_MUSE_SESSION": "fixture",
                          "SHEPHERD_MUSE_MODEL": "fixture", "SHEPHERD_MUSE_FULL_ACCESS": "1", "META_API_KEY": "stored-by-shepherd"]) { $1 }
            let environment = try MuseConfiguration(environment: launch, cwd: person.dir.path).childEnvironment(launch)
            return ("||\(home.path)", environment, loginShells)
        case .antigravity:
            var launch = AntigravityHarness.environment(inherited: person.host, loginPath: nil, fullAccess: true)
            launch.merge(commands) { $1 }
            launch.merge(["SHEPHERD_ANTIGRAVITY_BINARY": "/fixture/agy", "SHEPHERD_ANTIGRAVITY_HOME": shepherd("antigravity").path,
                          "SHEPHERD_ANTIGRAVITY_SESSION": "fixture", "SHEPHERD_ANTIGRAVITY_MODEL": "fixture",
                          "SHEPHERD_ANTIGRAVITY_FULL_ACCESS": "1"]) { $1 }
            let environment = try AntigravityConfiguration(environment: launch, cwd: person.dir.path).childEnvironment(launch)
            return ("||", environment, loginShells)
        }
    }

    @Test(arguments: Harness.allCases)
    func commandsHaveWhatTheirTerminalHas(harness: Harness) throws {
        let person = try PersonHome(scratch.make())
        let shell = try person.shell()
        try LoginShell.$suppliedEnvironment.withValue(shell) {
            let commands = CommandEnvironment.launch(fullAccess: true, support: person.support)
            let launched = try shells(harness, person, commands)
            for argv in launched.argv {
                #expect(try run(argv, launched.environment) == expected(person, folders: launched.folders), "\(argv.prefix(3))")
            }
        }
    }

    /// With tool hooks Codex's shells start from a folder of its own.
    @Test func aCodexThreadWithHooksGetsItToo() throws {
        let person = try PersonHome(scratch.make())
        try LoginShell.$suppliedEnvironment.withValue(person.shell()) {
            let home = person.support.appendingPathComponent("codex", isDirectory: true)
            var launch = CodexHarness.processEnvironment(inherited: person.host, loginPath: nil, home: home, fullAccess: true)
            launch.merge(CommandEnvironment.launch(fullAccess: true, support: person.support)) { $1 }
            launch.merge(["SHEPHERD_CODEX_BINARY": "/fixture/codex", "SHEPHERD_CODEX_HOME": home.path,
                          "SHEPHERD_CODEX_SESSION": "fixture", "SHEPHERD_CODEX_ACCESS": "full"]) { $1 }
            let configuration = try CodexConfiguration(environment: launch, cwd: person.dir.path, hookCommand: "/fixture/hook")
            try configuration.writeShellStartup()
            let environment = configuration.childEnvironment(launch)
            #expect(environment["ZDOTDIR"] == home.appendingPathComponent("zsh").path)
            for flags in [["-c"], ["-l", "-c"]] {
                #expect(try run(["/bin/zsh"] + flags + [Self.command], environment) == expected(person, folders: "|\(home.path)|"))
            }
        }
    }

    /// A `.zshenv` that prints or exits would answer for the hook, or skip it.
    @Test(arguments: [false, true]) func nothingOfThePersonsRunsAroundAHook(guarded: Bool) throws {
        let person = try PersonHome(scratch.make())
        let commands = try LoginShell.$suppliedEnvironment.withValue(person.shell()) {
            CommandEnvironment.shellStartup(CommandEnvironment.launch(fullAccess: true, support: person.support))
        }
        let home = try scratch.make()
        try Data("echo theirs; exit 0\n".utf8).write(to: home.appendingPathComponent(".zshenv"))
        let hook = home.appendingPathComponent("a hook")
        try PiHome.write(Data("#!/bin/sh\necho \"answer $1\" >&2\nexit 2\n".utf8), to: hook, mode: 0o700)
        let command = shellQuoted(hook.path) + " --tool-hook " + shellQuoted(home.appendingPathComponent("a socket").path)
        for flags in [["-c"], ["-l", "-c"]] {
            let result = try BoundedCommand.run(["/bin/zsh"] + flags + [guarded ? ToolHookHarness.blockingUnlessItRuns(command) : command],
                                                environment: commands.merging(["HOME": home.path, "PATH": "/usr/bin:/bin"]) { $1 }, timeout: 30)
            #expect(result.output.isEmpty && String(decoding: result.errors, as: UTF8.self) == "answer --tool-hook\n" && result.status == 2, "\(flags)")
        }
    }

    @Test func aRestrictedThreadGetsNoScript() throws {
        let person = try PersonHome(scratch.make())
        try LoginShell.$suppliedEnvironment.withValue(person.shell()) {
            let commands = CommandEnvironment.launch(fullAccess: false, support: person.support)
            #expect(commands == [CommandEnvironment.key: "", CommandEnvironment.pathKey: ""])
            #expect(CommandEnvironment.shellStartup(commands).isEmpty)
            #expect(KestrelLaunch.commandStartup(commands).isEmpty)
            #expect(MuseHarness.commandAccess(commands).isEmpty)
        }
    }

    @Test(arguments: [AgentEngine.codex, .muse, .antigravity])
    func aThreadThatAsksBeforeActingGetsNoScript(engine: AgentEngine) async throws {
        let commands = await SessionServer.commandEnvironment(
            for: Agent(name: "Thread", spaceID: SpaceID(), tabID: TabID()), launch: [:], support: try scratch.make(),
            engine: engine, options: [engine.rawValue: [HarnessSettings.Option.askFirst: HarnessSetting.on]])
        #expect(commands == [CommandEnvironment.key: "", CommandEnvironment.pathKey: ""])
    }

    @Test(arguments: [AgentEngine.pi, .kestrel, .claude, .codex, .muse, .antigravity])
    func aThreadStartedByAnAskingThreadGetsNoScriptOnAnyHarness(engine: AgentEngine) async throws {
        var started = Agent(name: "Child", spaceID: SpaceID(), tabID: TabID())
        started.startedBy = StartedBy(agentID: AgentID(), agentTitle: "Lead", at: 1, depth: 1, asksFirst: true)
        let commands = await SessionServer.commandEnvironment(
            for: started, launch: [:], support: try scratch.make(), engine: engine, options: [:])
        #expect(commands == [CommandEnvironment.key: "", CommandEnvironment.pathKey: ""])
    }

    /// Running the actual shell for a restricted thread on every harness proves the person's terminal exports never leak.
    @Test(arguments: Harness.allCases)
    func restrictedShellNeverGetsTerminalEnvironment(harness: Harness) throws {
        let person = try PersonHome(scratch.make())
        let commands = [CommandEnvironment.key: "", CommandEnvironment.pathKey: ""]
        let support = person.support
        let shepherd = { (name: String) in support.appendingPathComponent(name, isDirectory: true) }
        let probe = #"echo "${FIXTURE_EXPORT-}|${SSH_AUTH_SOCK-}|$(command -v fixture-tool || true)""#
        let environment: [String: String]
        let argv: [String]
        switch harness {
        case .pi:
            let home = PiHome(directory: shepherd("pi"), engine: PiEngine(command: ["/nonexistent/pi"], packageDirectory: nil,
                                                                          version: nil, node: .onPath("node")))
            try FileManager.default.createDirectory(at: home.directory, withIntermediateDirectories: true)
            try Data(home.restoreEnvScript.utf8).write(to: home.restoreEnv)
            environment = person.host.merging(commands) { $1 }
            argv = ["/bin/bash", "-c", home.shellCommandPrefix + "\n" + probe]
        case .kestrel:
            environment = person.host.merging(commands) { $1 }
            argv = ["/bin/zsh", "-c", KestrelLaunch.commandStartup(commands) + "exec /bin/zsh -c " + shellQuoted(probe)]
        case .claude:
            let root = shepherd("ClaudeCode")
            var launch = person.host
            launch["HOME"] = root.path
            launch.merge(commands) { $1 }
            let cli = person.dir.appendingPathComponent("claude")
            try PiHome.write(Data("#!/bin/sh\n".utf8), to: cli, mode: 0o700)
            let claudePerson = ClaudePerson(home: person.home, shell: launch)
            let account = ClaudeAccount(executable: cli, root: root, keys: StoredKey(), person: { claudePerson },
                                        temporary: person.dir.appendingPathComponent("tmp"))
            environment = try account.threadEnvironment()
            argv = [try #require(environment["CLAUDE_CODE_SHELL_PREFIX"]), probe]
        case .codex:
            let home = shepherd("codex")
            var launch = CodexHarness.processEnvironment(inherited: person.host, loginPath: nil, home: home, fullAccess: false)
            launch.merge(commands) { $1 }
            launch.merge(["SHEPHERD_CODEX_BINARY": "/fixture/codex", "SHEPHERD_CODEX_HOME": home.path,
                          "SHEPHERD_CODEX_SESSION": "fixture", "SHEPHERD_CODEX_ACCESS": "restricted"]) { $1 }
            environment = try CodexConfiguration(environment: launch, cwd: person.dir.path).childEnvironment(launch)
            argv = ["/bin/zsh", "-c", probe]
        case .muse:
            let home = shepherd("muse")
            var launch = MuseHarness.environment(home: home, inherited: person.host)
            launch.merge(MuseHarness.commandAccess(commands)) { $1 }
            launch.merge(["SHEPHERD_MUSE_BINARY": "/fixture/muse", "SHEPHERD_MUSE_HOME": home.path, "SHEPHERD_MUSE_SESSION": "fixture",
                          "SHEPHERD_MUSE_MODEL": "fixture", "SHEPHERD_MUSE_ASK": "1"]) { $1 }
            environment = try MuseConfiguration(environment: launch, cwd: person.dir.path).childEnvironment(launch)
            argv = ["/bin/zsh", "-c", probe]
        case .antigravity:
            var launch = AntigravityHarness.environment(inherited: person.host, loginPath: nil, fullAccess: false)
            launch.merge(commands) { $1 }
            launch.merge(["SHEPHERD_ANTIGRAVITY_BINARY": "/fixture/agy", "SHEPHERD_ANTIGRAVITY_HOME": shepherd("antigravity").path,
                          "SHEPHERD_ANTIGRAVITY_SESSION": "fixture", "SHEPHERD_ANTIGRAVITY_MODEL": "fixture"]) { $1 }
            environment = try AntigravityConfiguration(environment: launch, cwd: person.dir.path).childEnvironment(launch)
            argv = ["/bin/zsh", "-c", probe]
        }
        #expect(try run(argv, environment) == ["||"])
    }

    /// An MCP server's own settings, and a command's, are not the harness's to replace.
    @Test func whatACommandWasGivenStays() throws {
        let person = try PersonHome(scratch.make())
        let script = try CommandEnvironment.write(person: try person.shell(), inherited: [person.host], support: person.support)
        var environment = person.host
        environment["FIXTURE_EXPORT"] = "the server's"
        environment["XDG_CONFIG_HOME"] = "/fixture/server"
        let lines = try run(["/bin/sh", "-c", ". " + shellQuoted(script.path) + #"; echo "$FIXTURE_EXPORT|$XDG_CONFIG_HOME""#], environment)
        #expect(lines == ["the server's|/fixture/server"])
    }

    @Test func aShellThatFailsOrAnswersRubbishIsNotBelieved() throws {
        let dir = try scratch.make()
        for (name, body) in [("fails", "exit 1"), ("rubbish", "echo hello"), ("hangs", "exec /bin/sleep 30")] {
            let shell = dir.appendingPathComponent(name)
            try PiHome.write(Data("#!/bin/sh\n\(body)\n".utf8), to: shell, mode: 0o700)
            #expect(LoginShell.readInteractiveEnvironment(shell: shell.path, environment: ["PATH": "/usr/bin:/bin"], timeout: 1) == nil,
                    "\(name)")
        }
    }
}
