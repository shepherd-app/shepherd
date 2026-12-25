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

    /// `CLAUDE_CODE_SHELL_PREFIX` for a thread. It takes Claude's stored sign-in away from what Claude runs, then gives a
    /// full-access thread their environment (`CommandEnvironment`). Any other keeps the private home, with their git and
    /// gh settings named when they have them. A sign-in made in that home stays in use until they have their own.
    static func prefix(root: URL, person: ClaudePerson) throws -> String {
        let set = locations(person.shell)
        let config = set["XDG_CONFIG_HOME"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? person.home.appendingPathComponent(".config", isDirectory: true)
        func first(_ files: [URL]) -> URL? { files.first { FileManager.default.fileExists(atPath: $0.path) } }
        let hasGit = set["GIT_CONFIG_GLOBAL"] != nil
            || first([person.home.appendingPathComponent(".gitconfig"), config.appendingPathComponent("git/config")]) != nil
        let hasGH = set["GH_CONFIG_DIR"] != nil || first([config.appendingPathComponent("gh/hosts.yml")]) != nil
        let restore = person.shell[CommandEnvironment.key].flatMap { $0.isEmpty ? nil : $0 }

        var fallbacks = [String: String]()
        if !hasGH, first([root.appendingPathComponent(".config/gh/hosts.yml")]) != nil {
            fallbacks["GH_CONFIG_DIR"] = root.appendingPathComponent(".config/gh").path
        }
        if !hasGit, let own = first([root.appendingPathComponent(".gitconfig"), root.appendingPathComponent(".config/git/config")]) {
            fallbacks["GIT_CONFIG_GLOBAL"] = own.path
        }
        func export(_ values: [String: String]) -> [String] {
            values.sorted { $0.key < $1.key }.map { "export \($0.key)=\(shellQuoted($0.value))" }
        }
        var lines = ["#!/bin/sh", "unset ANTHROPIC_API_KEY CLAUDE_CODE_OAUTH_TOKEN"]
        if let restore {
            // Only what Claude Code itself was started with: a server's own setting stays.
            lines += ["[ \"${HOME-}\" != \(shellQuoted(root.path)) ] || unset HOME", "[ \"${LANG-}\" != en_US.UTF-8 ] || unset LANG",
                      ". \(shellQuoted(restore))",
                      // An app started from Finder has no locale to hand on, and without one a command garbles accented text.
                      "[ -n \"${LANG-}${LC_ALL-}${LC_CTYPE-}\" ] || export LANG=en_US.UTF-8"] + export(fallbacks)
        } else if hasGit || hasGH {
            lines += export(set.merging(["HOME": person.home.path]) { $1 }.merging(fallbacks) { $1 })
        }
        // The shell Claude Code runs commands in without a prefix. `-f`: their `.zshenv` could print into an MCP
        // server's output or undo these. `noequals`: an MCP argument such as `=x` is not a command to look up.
        // `nonomatch`: a pattern that matches no file (`--include=*.swift`) is passed on, as in bash, not the end of the command.
        lines.append(#"exec /bin/zsh -f -o noequals -o nonomatch -c "$1""#)
        // Claude Code splits a prefix at " -" into a program and its arguments.
        let folder = root.path.contains(" -") ? try ClaudeAccount.temporaryDirectory() : root
        // Claude Code reads this anew for each command, while other threads' turns write theirs: one file per access.
        let script = folder.appendingPathComponent(restore == nil ? "command-shell" : "command-shell-full")
        try PiHome.write(Data((lines.joined(separator: "\n") + "\n").utf8), to: script, mode: 0o700)
        return script.path
    }
}
