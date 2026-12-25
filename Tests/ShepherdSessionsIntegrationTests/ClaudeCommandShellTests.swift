import Foundation
import ShepherdTestKit
import ShepherdTestSupport
import Testing
@testable import ShepherdSessions

/// Made-up homes throughout: nothing here reads this Mac's git or gh settings.
@Suite("Claude Code thread commands")
struct ClaudeCommandShellTests {
    private struct NoKeys: ClaudeAPIKeyStore {
        func read() -> String? { nil }
        func write(_ key: String?) throws {}
    }

    private struct Mac {
        let dir: URL
        var person: URL { dir.appendingPathComponent("person", isDirectory: true) }
        /// Spaces, as in Application Support.
        var root: URL { dir.appendingPathComponent("Application Support (Dev)/ClaudeCode", isDirectory: true) }

        func write(_ text: String, to url: URL) throws {
            // The account refuses a folder others can read.
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }

        /// One turn through the adapter, whose stand-in CLI runs `command` the way Claude Code 2.1.354 runs a shell
        /// command: in zsh, or with a prefix, as one argument to it.
        func turn(_ command: String, shell: [String: String] = [:]) async throws -> String {
            let cli = dir.appendingPathComponent("cli")
            let script = """
            #!/bin/sh
            IFS= read -r request
            printf '%s\\n' "$HOME" > '\(dir.path)/cli-home'
            if test -n "$CLAUDE_CODE_SHELL_PREFIX"; then
              "$CLAUDE_CODE_SHELL_PREFIX" \(shellQuoted(command)) > '\(dir.path)/out'
            else
              /bin/zsh -c \(shellQuoted(command)) > '\(dir.path)/out'
            fi
            touch '\(dir.path)/ran'
            echo '{"type":"result","is_error":false}'
            """
            try PiHome.write(Data(script.utf8), to: cli, mode: 0o700)
            let person = ClaudePerson(home: person, shell: shell)
            let account = ClaudeAccount(executable: cli, root: root, keys: NoKeys(), person: { person })
            let adapter = try ClaudeAdapter(["--model", "sonnet", "--session", dir.appendingPathComponent("messages.jsonl").path,
                                             "--executable", cli.path, "--workspace", dir.path, "--instructions", cli.path,
                                             "--tools", "default", "--mcp-config", dir.appendingPathComponent("mcp.json").path],
                                            account: account, relay: ClaudeToolRelay { _ in })
            try? FileManager.default.removeItem(at: dir.appendingPathComponent("ran"))
            try adapter.receive(["type": "prompt", "message": "go"])
            try await eventually("command ran") { FileManager.default.fileExists(atPath: dir.appendingPathComponent("ran").path) }
            return try String(contentsOf: dir.appendingPathComponent("out"), encoding: .utf8)
        }
    }

    private let scratch = ScratchDirectories()

    @Test func commandsReadTheirGitSettingsAsTheyDoOutside() async throws {
        let mac = Mac(dir: try scratch.make())
        try mac.write("""
        [include]
            path = ~/included
        [includeIf "gitdir:~/work/"]
            path = ~/work-identity
        [core]
            excludesFile = ~/ignored
        """, to: mac.person.appendingPathComponent(".gitconfig"))
        try mac.write("[user]\n\tname = Fixture Person\n", to: mac.person.appendingPathComponent("included"))
        try mac.write("[user]\n\temail = work@example.test\n", to: mac.person.appendingPathComponent("work-identity"))
        try mac.write("[fixture]\n\tsecond = xdg\n", to: mac.person.appendingPathComponent(".config/git/config"))
        try mac.write("*.scratch\n", to: mac.person.appendingPathComponent("ignored"))

        let out = try await mac.turn("""
        git init -q "$HOME/work/repo" && cd "$HOME/work/repo" && touch a.scratch &&
        git config user.name && git config user.email && git config fixture.second && git status --porcelain &&
        echo "$CLAUDE_CONFIG_DIR"
        """)
        #expect(out.split(separator: "\n").map(String.init)
            == ["Fixture Person", "work@example.test", "xdg", mac.root.appendingPathComponent("config").path])
        // Claude Code itself keeps its private home.
        let own = try String(contentsOf: mac.dir.appendingPathComponent("cli-home"), encoding: .utf8)
        #expect(own == mac.root.path + "\n")
    }

    @Test func whatTheirShellSetsWins() async throws {
        let mac = Mac(dir: try scratch.make())
        let moved = mac.dir.appendingPathComponent("moved dir's")
        try mac.write("fixture", to: moved.appendingPathComponent("gh/hosts.yml"))
        try mac.write("signed in here", to: mac.root.appendingPathComponent(".config/gh/hosts.yml"))
        let out = try await mac.turn(#"echo "$XDG_CONFIG_HOME|$GH_CONFIG_DIR|$GIT_CONFIG_GLOBAL""#,
                                     shell: ["XDG_CONFIG_HOME": moved.path, "GIT_CONFIG_GLOBAL": "/fixture/gitconfig",
                                             "UNRELATED": "no"])
        #expect(out == "\(moved.path)||/fixture/gitconfig\n")
        let named = try await mac.turn(#"echo "$GH_CONFIG_DIR""#, shell: ["GH_CONFIG_DIR": "/fixture/gh"])
        #expect(named == "/fixture/gh\n")
    }

    @Test func aSignInMadeInAThreadStaysWhenTheyHaveNone() async throws {
        let mac = Mac(dir: try scratch.make())
        try mac.write("fixture", to: mac.root.appendingPathComponent(".config/gh/hosts.yml"))
        try mac.write("[user]\n\tname = Thread Name\n", to: mac.root.appendingPathComponent(".gitconfig"))
        // Theirs has git settings but no gh sign-in, then the other way round.
        try mac.write("[user]\n\tname = Fixture Person\n", to: mac.person.appendingPathComponent(".gitconfig"))
        #expect(try await mac.turn(#"echo "$GH_CONFIG_DIR"; git config --global user.name"#)
            == "\(mac.root.path)/.config/gh\nFixture Person\n")
        try FileManager.default.removeItem(at: mac.person.appendingPathComponent(".gitconfig"))
        try mac.write("fixture", to: mac.person.appendingPathComponent(".config/gh/hosts.yml"))
        #expect(try await mac.turn(#"echo "$GH_CONFIG_DIR"; git config --global user.name"#) == "\nThread Name\n")
    }

    @Test func nothingChangesWithoutSettingsOfTheirs() async throws {
        let mac = Mac(dir: try scratch.make())
        try FileManager.default.createDirectory(at: mac.person, withIntermediateDirectories: true)
        let out = try await mac.turn(#"echo "$HOME|$GH_CONFIG_DIR|$GIT_CONFIG_GLOBAL""#, shell: ["XDG_CONFIG_HOME": "/fixture"])
        #expect(out == "\(mac.root.path)||\n")
    }

    @Test func accountCommandsStaySeparate() throws {
        let mac = Mac(dir: try scratch.make())
        try mac.write("", to: mac.person.appendingPathComponent(".gitconfig"))
        let person = ClaudePerson(home: mac.person, shell: [:])
        let account = ClaudeAccount(executable: mac.dir.appendingPathComponent("cli"), root: mac.root, keys: NoKeys(), person: { person })
        #expect(try account.environment()["CLAUDE_CODE_SHELL_PREFIX"] == nil)
        #expect(try account.isolatedEnvironment()["CLAUDE_CODE_SHELL_PREFIX"] == nil)
        #expect(try account.threadEnvironment()["CLAUDE_CODE_SHELL_PREFIX"] != nil)
    }

    @Test func commandsRunInTheShellTheyRanInWithoutAPrefix() async throws {
        let mac = Mac(dir: try scratch.make())
        try FileManager.default.createDirectory(at: mac.person, withIntermediateDirectories: true)
        // zsh syntax, and an argument zsh would otherwise look up as a command.
        let command = #"echo "$0 $ZSH_VERSION"; cat <(echo substituted); echo -n joined; echo =ls"#
        let without = try await mac.turn("setopt noequals; " + command)
        try mac.write("", to: mac.person.appendingPathComponent(".gitconfig"))
        try mac.write("echo noise\nexport HOME=/moved\n", to: mac.person.appendingPathComponent(".zshenv"))
        // No `setopt` here: a stdio MCP server's line has none of Claude Code's.
        let with = try await mac.turn(command)
        #expect(with == without)
        #expect(with.hasPrefix("/bin/zsh "))
        #expect(with.hasSuffix("\nsubstituted\njoined=ls\n"))
    }

    @Test func aPatternThatMatchesNothingDoesNotEndTheCommand() async throws {
        let mac = Mac(dir: try scratch.make())
        try mac.write("", to: mac.person.appendingPathComponent(".gitconfig"))
        #expect(try await mac.turn("echo --include=*.nothing; echo after") == "--include=*.nothing\nafter\n")
    }

    /// Claude Code reads the file anew for each command and MCP server, while other threads' turns start.
    @Test(arguments: [true, false])
    func aThreadKeepsItsAccessWhenAnotherThreadsTurnStarts(fullAccessFirst: Bool) throws {
        let mac = Mac(dir: try scratch.make())
        let restore = mac.dir.appendingPathComponent("environment.sh")
        try mac.write("export HOME=/fixture/theirs FIXTURE_THEIRS=theirs\n", to: restore)
        func prefix(fullAccess: Bool) throws -> String {
            let shell = [CommandEnvironment.key: fullAccess ? restore.path : ""]
            return try ClaudeCommandShell.prefix(root: mac.root, person: ClaudePerson(home: mac.person, shell: shell))
        }
        let first = try prefix(fullAccess: fullAccessFirst)
        let second = try prefix(fullAccess: !fullAccessFirst)
        for (script, fullAccess) in [(first, fullAccessFirst), (second, !fullAccessFirst)] {
            let result = try BoundedCommand.run([script, #"echo "$HOME|${FIXTURE_THEIRS-}""#],
                                                environment: ["HOME": mac.root.path, "PATH": "/usr/bin:/bin"], timeout: 30)
            #expect(String(decoding: result.output, as: UTF8.self) == (fullAccess ? "/fixture/theirs|theirs\n" : "\(mac.root.path)|\n"))
        }
    }

    /// An app started from Finder has no locale of its own to give a command.
    @Test(arguments: [("", "en_US.UTF-8"), ("export LANG=de_DE.UTF-8", "de_DE.UTF-8")])
    func aCommandKeepsALocale(theirs: String, expected: String) throws {
        let mac = Mac(dir: try scratch.make())
        let restore = mac.dir.appendingPathComponent("environment.sh")
        try mac.write(theirs + "\n", to: restore)
        let script = try ClaudeCommandShell.prefix(root: mac.root, person: ClaudePerson(home: mac.person, shell: [CommandEnvironment.key: restore.path]))
        let result = try BoundedCommand.run([script, #"echo "$LANG""#],
                                            environment: ["HOME": mac.root.path, "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"], timeout: 30)
        #expect(String(decoding: result.output, as: UTF8.self) == expected + "\n")
    }

    @Test func theLaunchCarriesWhereTheirShellKeepsGitAndGh() {
        let shell = ["XDG_CONFIG_HOME": "/fixture/config", "GH_CONFIG_DIR": "", "GIT_CONFIG_GLOBAL": "/fixture/gitconfig",
                     "PATH": "/fixture/bin", "UNRELATED": "no"]
        LoginShell.$suppliedEnvironment.withValue(shell) {
            #expect(ClaudeCommandShell.hostLocations
                == ["XDG_CONFIG_HOME": "/fixture/config", "GIT_CONFIG_GLOBAL": "/fixture/gitconfig", "PATH": "/fixture/bin"])
        }
    }
}
