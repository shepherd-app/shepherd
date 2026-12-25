import Darwin
import Foundation

/// The person whose Mac this is: their home folder and where their git and gh settings are, not the thread's.
package struct ClaudePerson: Sendable {
    package var home: URL
    package var shell: [String: String]

    package init(home: URL, shell: [String: String]) {
        self.home = home
        self.shell = shell
    }

    /// From the account database, since the adapter's own `HOME` is Shepherd's folder. What their login shell sets
    /// arrives with the launch (`ClaudeCommandShell.hostLocations`), so no turn waits on a shell.
    static var current: ClaudePerson? {
        getpwuid(geteuid()).flatMap { entry in
            entry.pointee.pw_dir.map {
                ClaudePerson(home: URL(fileURLWithPath: String(cString: $0), isDirectory: true),
                             shell: ProcessInfo.processInfo.environment)
            }
        }
    }
}

/// Claude Code keeps its private `HOME`; what it runs for the person (shell commands and stdio MCP servers) gets theirs,
/// as a Pi or Codex thread's does. Naming their files in `GH_CONFIG_DIR` and `GIT_CONFIG_GLOBAL` isn't enough: git
/// expands `~` in includes, signing keys and ignore files from `HOME`.
enum ClaudeCommandShell {
    /// Where a shell can move git's and gh's settings. `shepherd-children.ts` carries the same names to a Pi thread's helper.
    static func locations(_ environment: [String: String]) -> [String: String] {
        environment.filter { ["XDG_CONFIG_HOME", "GH_CONFIG_DIR", "GIT_CONFIG_GLOBAL"].contains($0.key) && !$0.value.isEmpty }
    }

    /// What the host adds to a Claude launch: as the login shell sets them, else as the host has them. Blocking the first time.
    static var hostLocations: [String: String] {
        let shell = LoginShell.exported ?? ProcessInfo.processInfo.environment
        return locations(shell).merging(shell.filter { $0.key == "PATH" && !$0.value.isEmpty }) { $1 }
    }

    /// The PATH a turn's Claude Code starts with, which it gives each command in its shell snapshot, after the prefix ran.
    /// Without the person's folders a thread has no gh, node or pnpm. The system's come first, so `stat` and `sed` stay
    /// macOS's where the person also has GNU's.
    static func path(_ person: ClaudePerson) -> String {
        let system = ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        let own = (person.shell["PATH"] ?? "").split(separator: ":").map(String.init)
        return (system + own.filter { $0.hasPrefix("/") && !system.contains($0) }).joined(separator: ":")
    }

    /// `CLAUDE_CODE_SHELL_PREFIX` for a thread, or nil to leave its commands in the private home: they have no git or
    /// gh settings. A sign-in made in that home stays in use until they have their own.
    static func prefix(root: URL, person: ClaudePerson) throws -> String? {
        let set = locations(person.shell)
        let config = set["XDG_CONFIG_HOME"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? person.home.appendingPathComponent(".config", isDirectory: true)
        func first(_ files: [URL]) -> URL? { files.first { FileManager.default.fileExists(atPath: $0.path) } }
        let hasGit = set["GIT_CONFIG_GLOBAL"] != nil
            || first([person.home.appendingPathComponent(".gitconfig"), config.appendingPathComponent("git/config")]) != nil
        let hasGH = set["GH_CONFIG_DIR"] != nil || first([config.appendingPathComponent("gh/hosts.yml")]) != nil
        // Claude Code splits a prefix at " -" into a program and its arguments.
        let script = root.appendingPathComponent("command-shell")
        guard hasGit || hasGH, !script.path.contains(" -") else { return nil }

        var exports = set.merging(["HOME": person.home.path]) { $1 }
        if !hasGH, first([root.appendingPathComponent(".config/gh/hosts.yml")]) != nil {
            exports["GH_CONFIG_DIR"] = root.appendingPathComponent(".config/gh").path
        }
        if !hasGit, let own = first([root.appendingPathComponent(".gitconfig"), root.appendingPathComponent(".config/git/config")]) {
            exports["GIT_CONFIG_GLOBAL"] = own.path
        }
        let lines = ["#!/bin/sh"] + exports.sorted { $0.key < $1.key }.map { "export \($0.key)=\(shellQuoted($0.value))" }
            // The shell Claude Code runs commands in without a prefix. `-f`: their `.zshenv` could print into an MCP
            // server's output or undo these. `noequals`: an MCP argument such as `=x` is not a command to look up.
            // `nonomatch`: a pattern that matches no file (`--include=*.swift`) is passed on, as in bash, not the end of the command.
            + [#"exec /bin/zsh -f -o noequals -o nonomatch -c "$1""#]
        try PiHome.write(Data((lines.joined(separator: "\n") + "\n").utf8), to: script, mode: 0o700)
        return script.path
    }
}
