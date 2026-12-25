import Foundation
import ShepherdRemote

/// The person's terminal environment for the commands a thread runs, replayed just before each one. Every harness uses the
/// one script; only how its shell reaches it differs. Only a full-access launch is given it.
enum CommandEnvironment {
    /// In a launch's environment: the script's path, empty for a thread that gets none. Only paths travel, never values.
    static let key = "_SHEPHERD_COMMAND_ENV"
    /// Their login PATH, for a harness whose own PATH Shepherd builds (Claude Code, which writes it over its commands').
    static let pathKey = "_SHEPHERD_COMMAND_PATH"

    /// What a launch adds, after writing the script. Blocking the first time: it reads their shell.
    static func launch(fullAccess: Bool, support: URL) -> [String: String] {
        let none = [key: "", pathKey: ""]
        guard fullAccess, let person = LoginShell.exported else { return none }
        do {
            let script = try write(person: person, inherited: [ProcessInfo.processInfo.environment, LoginShell.profile ?? [:]],
                                   support: support)
            return [key: script.path, pathKey: person["PATH"] ?? ""]
        } catch {
            ShepherdLog.warning("thread commands keep the harness's environment: couldn't write their shell script")
            return none
        }
    }

    static func write(person: [String: String], inherited: [[String: String]], support: URL) throws -> URL {
        let folder = support.appendingPathComponent("command-environment", isDirectory: true)
        let zsh = folder.appendingPathComponent("zsh", isDirectory: true)
        try FileManager.default.createDirectory(at: zsh, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = folder.appendingPathComponent("environment.sh")
        let text = script(person: person, inherited: inherited, support: support.path, path: file.path)
        try PiHome.write(Data(text.utf8), to: file, mode: 0o600)
        try PiHome.write(Data(zshenv.utf8), to: zsh.appendingPathComponent(".zshenv"), mode: 0o600)
        try PiHome.write(Data(zprofile.utf8), to: zsh.appendingPathComponent(".zprofile"), mode: 0o600)
        return file
    }

    /// What makes the zsh or bash a harness starts for a command run the script; nothing without one.
    static func shellStartup(_ environment: [String: String]) -> [String: String] {
        guard let script = environment[key], !script.isEmpty else { return [:] }
        let zsh = URL(fileURLWithPath: script).deletingLastPathComponent().appendingPathComponent("zsh")
        return [key: script, "ZDOTDIR": zsh.path, "BASH_ENV": script]
    }

    /// Theirs that a command must not take: the shell's own bookkeeping, the terminal the value was read in, the temporary
    /// folder the harness chose, the harnesses' own folders and names a shell won't take.
    private static let kept: Set<String> = [
        "PATH", "PWD", "OLDPWD", "SHLVL", "_", "TMPDIR",
        "TERM", "TERMCAP", "TERMINFO", "COLORTERM", "TERM_PROGRAM", "TERM_PROGRAM_VERSION", "TERM_SESSION_ID",
        "COLUMNS", "LINES", "TMUX", "TMUX_PANE", "STY",
        "CLAUDE_CONFIG_DIR", "CLAUDE_CODE_SHELL_PREFIX", "CODEX_HOME", "MUSE_HOME",
        "UID", "EUID", "GID", "EGID", "PPID", "USERNAME", "BASHOPTS", "SHELLOPTS",
        "path", "cdpath", "fpath", "manpath", "module_path", "status", "argv",
    ]

    private static func takes(_ name: String) -> Bool {
        !kept.contains(name) && !name.hasPrefix("SHEPHERD_") && !name.hasPrefix("_SHEPHERD_")
            && name.first.map { $0.isASCII && ($0.isLetter || $0 == "_") } == true
            && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
    }

    /// POSIX, for sh, bash and zsh, and silent: an MCP server's command goes through it too. A variable is replaced only
    /// when it is unset or still what the harness merely inherited, so one a server or a command was given stays.
    static func script(person: [String: String], inherited: [[String: String]], support: String, path: String) -> String {
        let q = shellQuoted
        var lines = ["# Written by Shepherd: your shell's environment for a thread's commands. Private to you."]
        // Shepherd's private folders, then its stored keys, wherever a harness put them.
        for name in ["HOME", "CFFIXED_USER_HOME", "XDG_CONFIG_HOME", "XDG_STATE_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME"] {
            lines.append("case ${\(name)-} in \(q(support))/*) unset \(name) ;; esac")
        }
        lines.append("case ${CLAUDE_CONFIG_DIR-} in \(q(support))/*) unset ANTHROPIC_API_KEY CLAUDE_CODE_OAUTH_TOKEN ;; esac")
        lines.append("case ${MUSE_HOME-} in \(q(support))/*) unset META_API_KEY ;; esac")
        lines.append("[ \"${BASH_ENV-}\" != \(q(path)) ] || unset BASH_ENV")
        for (name, value) in person.sorted(by: { $0.key < $1.key }) where takes(name) {
            let old = Set(inherited.compactMap { $0[name] }).subtracting([value]).sorted()
            if old.isEmpty {
                lines.append("[ -n \"${\(name)+x}\" ] || export \(name)=\(q(value))")
            } else {
                let tests = ["[ -z \"${\(name)+x}\" ]"] + old.map { "[ \"${\(name)-}\" = \(q($0)) ]" }
                lines.append("if \(tests.joined(separator: " || ")); then export \(name)=\(q(value)); fi")
            }
        }
        if let theirs = person["PATH"], !theirs.isEmpty {
            // Theirs first, then whatever the harness added.
            lines += [
                "_shepherd_path=\(q(theirs)) _shepherd_rest=${PATH-}",
                "while [ -n \"$_shepherd_rest\" ]; do",
                "  _shepherd_entry=${_shepherd_rest%%:*}",
                "  case $_shepherd_rest in *:*) _shepherd_rest=${_shepherd_rest#*:} ;; *) _shepherd_rest= ;; esac",
                "  case :$_shepherd_path: in *:\"$_shepherd_entry\":*) ;; *) _shepherd_path=$_shepherd_path:$_shepherd_entry ;; esac",
                "done",
                "export PATH=\"$_shepherd_path\"",
                "unset _shepherd_path _shepherd_rest _shepherd_entry",
            ]
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Codex runs a hook as `zsh -c`, which reads the person's `.zshenv` first: one that prints, reads stdin or exits
    /// would block every call, or skip a hook's answer. So zsh reads Shepherd's `.zshenv` here, which runs nothing around
    /// a hook, bare or as `ToolHookHarness.blockingUnlessItRuns` guards it, and hands every other shell to the person's
    /// own, then to the script.
    static let zshenv = #"""
    # Written by Shepherd for the shells a thread's harness starts.
    # Around a tool hook nothing else runs: it would swallow or add to what the hook reads and says.
    [[ $ZSH_EXECUTION_STRING == (\'|/bin/sh\ -c\ \')*\ --tool-hook\ *\' ]] && return
    # Every other shell starts as it would without this file.
    unset ZDOTDIR
    [[ -r $HOME/.zshenv ]] && source $HOME/.zshenv
    if [[ -r ${_SHEPHERD_COMMAND_ENV-} ]]; then
      # A login shell's /etc/zprofile reorders PATH, so there the script runs after it, from .zprofile beside this file.
      if [[ -o login && -z ${ZDOTDIR-} ]]; then ZDOTDIR=${_SHEPHERD_COMMAND_ENV:h}/zsh
      else . $_SHEPHERD_COMMAND_ENV; fi
    fi

    """#

    static let zprofile = #"""
    # Written by Shepherd for the login shells a thread's harness starts.
    [[ $ZSH_EXECUTION_STRING == (\'|/bin/sh\ -c\ \')*\ --tool-hook\ *\' ]] && return
    unset ZDOTDIR
    [[ -r $HOME/.zprofile ]] && source $HOME/.zprofile
    [[ ! -r ${_SHEPHERD_COMMAND_ENV-} ]] || . $_SHEPHERD_COMMAND_ENV

    """#
}
