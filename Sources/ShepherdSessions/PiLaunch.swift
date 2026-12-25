import Foundation

/// Every line that starts Shepherd's pi, or the node Shepherd's own scripts run on, built in one
/// place. Each pi line execs the launcher in Shepherd's pi home (`PiHome.launcher`), never a
/// `pi` looked up on PATH; the launcher pins the home and starts the engine. `PiLaunchTests`
/// pins each line.
///
/// The pi lines run in a login shell: it carries the user's PATH to pi's tools and their
/// provider keys to pi. Every value on a line is single-quoted.
public enum PiLaunch {
    /// `/bin/zsh -l -c <script> [positional…]`: the positional words are the script's `$0`, `$1`, ….
    public struct Line: Equatable, Sendable {
        public var script: String
        public var positional: [String]

        public init(script: String, positional: [String] = []) {
            self.script = script
            self.positional = positional
        }

        public var argv: [String] { ["/bin/zsh", "-l", "-c", script] + positional }
    }

    /// A session path outside Shepherd's pi home (principle 4: pi writes only Shepherd's files).
    public struct OutsideHome: Error, CustomStringConvertible, Equatable {
        public let path: String
        public var description: String { "Shepherd hands pi only session paths inside its own pi home, not \(path)." }
    }

    /// An agent's `pi --mode rpc` in `cwd`, reopening the pi session it was last in, with its
    /// sessions in `home.sessionDirectory(forCwd:)` (`--session-dir`, which wins over anything the
    /// environment or a project's settings say). The `cd` runs after the login shell's startup
    /// files, so a `cd` in them can't move pi. `model` and `thinking` go only to a fresh session;
    /// `extensions` load in order. A space's own configuration always loads (`--approve`): adding
    /// a space is the decision to run it. `untrustedProject` (an agent in the user's home folder,
    /// whose `.pi` is pi's global config, not a project) and the coordinator pass `--no-approve`.
    /// Throws when the session folder resolves outside the home.
    public static func agent(home: PiHome, cwd: String, sessionID: String, model: String?, thinking: String?,
                             extensions: [String], untrustedProject: Bool = false, coordinator: Bool = false,
                             readOnly: Bool = false) throws -> Line {
        let sessionDirectory = home.sessionDirectory(forCwd: cwd).path
        guard home.contains(sessionDirectory) else { throw OutsideHome(path: sessionDirectory) }
        var script = "cd -- \(quoted(cwd)) && exec \(quoted(home.launcher.path)) --mode rpc --session-dir \(quoted(sessionDirectory))"
            + " --session-id \(quoted(sessionID))"
        script += untrustedProject || coordinator ? " --no-approve" : " --approve"
        // `--no-tools` would also drop the Project tools its extension registers; built-ins only. The person's own skills and
        // prompt templates stay on, so a `$skill` or `/template` sent from the Project's composer reaches the coordinator expanded,
        // as in any thread. Its project's are not loaded (`--no-approve`), and with no read tool pi lists no skill in its prompt.
        if coordinator { script += " --no-builtin-tools --no-extensions --no-context-files" }
        // A side chat (`/btw`) reads and searches the thread's folder and changes nothing: an allowlist drops every other tool,
        // the extensions' included, and pi's own MCP stays off (an MCP tool could act on anything).
        if readOnly { script += " --tools read,grep,find,ls --no-mcp" }
        if let model { script += " --model \(quoted(model))" }
        if let thinking { script += " --thinking \(quoted(thinking))" }
        for path in extensions { script += " -e \(quoted(path))" }
        return Line(script: script)
    }

    /// One-shot capability RPC requests, with no persisted session or prompt, from inside
    /// the home so a project's `.shepherd` never applies. Keeps provider extensions for their models.
    public static func listModels(home: PiHome) -> Line {
        Line(script: "cd -- \(quoted(home.directory.path)) && exec \(quoted(home.launcher.path))"
             + " --mode rpc --no-session --no-tools --no-skills --no-prompt-templates --no-themes --no-context-files --no-approve")
    }

    /// `pi update --models` from inside the home: fetches pi.dev's newer model catalog into the
    /// home's `models-store.json`, which every later pi overlays on its bundled catalog. The
    /// launcher's `PI_OFFLINE` keeps agents from refreshing it themselves.
    public static func refreshModels(home: PiHome) -> Line {
        Line(script: "cd -- \(quoted(home.directory.path)) && exec \(quoted(home.launcher.path)) update --models")
    }

    /// `pi mcp <arguments>` from inside the home, so no project's `.shepherd` applies: what Settings ▸
    /// MCP servers runs for a server's state and tools (`list --json`) and for signing in and out
    /// (`login <server>`, `logout <server>`). pi's own MCP does the work; the launcher passes
    /// `mcp` to the engine as its first argument (a `-e` before it would hide the subcommand).
    public static func mcp(home: PiHome, arguments: [String]) -> Line {
        Line(script: "cd -- \(quoted(home.directory.path)) && exec \(quoted(home.launcher.path)) mcp"
             + arguments.map { " " + quoted($0) }.joined())
    }

    /// pi's modular `mcp` command module, which takes an `openUrl` option the CLI doesn't expose.
    public static let mcpCommandModule = "dist/extensions/mcp/cli.js"

    /// `pi mcp login <server>` for a sign-in a remote client started: pi's own command run by
    /// `script` (Extensions/shepherd-mcp-login.mjs) on the engine's node with the launcher's pins,
    /// so the page is printed and never opens in this Mac's browser. Nil when the engine ships no
    /// package (a stand-in engine): the caller runs `mcp` instead.
    public static func mcpLogin(home: PiHome, script: String, server: String, timeout: Int) -> Line? {
        guard let package = home.engine.packageDirectory else { return nil }
        let module = URL(fileURLWithPath: package).appendingPathComponent(mcpCommandModule).path
        return Line(script: clearedEnvironment(home: home)
                        + home.pins.map { "export \($0.0)=\(quoted($0.1)); " }.joined()
                        + "cd -- \(quoted(home.directory.path)) && exec \(word(home.engine.node)) \"$0\" \"$1\" \"$2\" \"$3\" \"$4\"",
                    positional: [script, module, home.directory.path, server, String(timeout)])
    }

    /// One MCP tool call for a loop (`LoopMCP`): `script` (Extensions/shepherd-loop-mcp.mjs) on the
    /// engine's node with the launcher's pins, from a login shell so a stdio server's command finds
    /// the person's PATH. The request goes on stdin. Nil when the engine ships no package.
    public static func loopMCP(home: PiHome, script: String) -> Line? {
        guard let package = home.engine.packageDirectory else { return nil }
        return Line(script: clearedEnvironment(home: home)
                        + home.pins.map { "export \($0.0)=\(quoted($0.1)); " }.joined()
                        + "cd -- \(quoted(home.directory.path)) && exec \(word(home.engine.node)) \"$0\" \"$1\" \"$2\"",
                    positional: [script, package, home.directory.path])
    }

    /// A Kestrel thread's remote MCP sign-in, renewed by pi's own OAuth provider (`KestrelMCPCredentials`): `script`
    /// (Extensions/shepherd-mcp-credential.mjs) on the engine's node with the launcher's pins, as `loopMCP`. The request
    /// goes on stdin. Nil when the engine ships no package.
    public static func mcpCredential(home: PiHome, script: String) -> Line? {
        loopMCP(home: home, script: script)
    }

    /// Whether `cwd` is the user's home folder, which no agent's pi trusts as a project.
    public static func isHomeFolder(_ cwd: String, userHome: String) -> Bool {
        PiHome.canonical(cwd) == PiHome.canonical(userHome)
    }

    /// A one-shot draft (PR descriptions, commit messages from review): the prompt alone on
    /// `model`, with no session, tools, extensions, skills, templates, themes or context files.
    public static func draft(home: PiHome, model: String, prompt: String) -> Line {
        Line(script: draftScript(home: home, model: model) + " -- \(quoted(prompt))")
    }

    /// The same, with the prompt read from a file: a conversation's words never show in the process list.
    static func draft(home: PiHome, model: String, promptFile: URL) -> Line {
        Line(script: draftScript(home: home, model: model) + " < \(quoted(promptFile.path))")
    }

    private static func draftScript(home: PiHome, model: String) -> String {
        "exec \(quoted(home.launcher.path)) --print --no-session --no-tools --no-extensions --no-skills "
            + "--no-prompt-templates --no-themes --no-context-files --no-approve --thinking low "
            + "--model \(quoted(model))"
    }

    /// A line that starts no pi and says why (`PiHomeProblem`), exiting `refusedExitCode`, so the
    /// agent's start fails with the reason (`NativeStartProblem.Kind.homeUnsafe`).
    public static func refused(_ problem: PiHomeProblem, harness: String = "pi") -> Line {
        Line(script: "print -r -u2 -- \(quoted(refusalStart + harness + ": " + problem.message)); exit \(refusedExitCode)")
    }

    /// How a refused start begins its one line (the harness's name follows), and exits.
    static let refusalStart = "Shepherd won't start "
    public static let refusalPrefix = refusalStart + "pi: "
    public static let refusedExitCode: Int32 = 78
    private static let folderMissing = ": folder missing: "
    /// pi's refusal for a missing folder (`NativeStartProblem.Kind.folderMissing`).
    public static let folderMissingPrefix = refusalStart + "pi" + folderMissing

    /// A refusal for a missing folder, whichever harness it names.
    static func refusesMissingFolder(_ line: String) -> Bool { line.hasPrefix(refusalStart) && line.contains(folderMissing) }

    /// Shell words that unset every `PI_*`, `JITI_*`, `NODE_*` and `OPENSSL_CONF` but
    /// `NODE_EXTRA_CA_CERTS`, for a line that runs Shepherd's own node after a login shell: keeps
    /// the user's own value, else falls back to `home`'s keychain export
    /// (`PiHome.keychainCertificatesFile`) when it isn't empty, exactly as the launcher does
    /// (`PiHome.launcherScript`).
    static func clearedEnvironment(home: PiHome) -> String {
        "_shepherd_ca=${NODE_EXTRA_CA_CERTS-}; unset -m 'PI_*' 'JITI_*' 'NODE_*' 'OPENSSL_CONF'; "
            + "if [[ -n $_shepherd_ca ]]; then export NODE_EXTRA_CA_CERTS=$_shepherd_ca; "
            + "elif [[ -s \(quoted(home.keychainCertificatesFile.path)) ]]; then export NODE_EXTRA_CA_CERTS=\(quoted(home.keychainCertificatesFile.path)); fi; "
            + "unset _shepherd_ca; "
    }

    /// The engine's node as argv: its path, or `env` finding the tests' node on PATH.
    static func node(_ engine: PiEngine) -> [String] {
        switch engine.node {
        case .executable(let path): [path]
        case .onPath(let name): ["/usr/bin/env", name]
        }
    }

    /// A program as a shell word: a plain name bare, anything else quoted.
    static func word(_ program: PiEngine.Program) -> String {
        switch program {
        case .onPath(let name):
            name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) } && !name.isEmpty ? name : quoted(name)
        case .executable(let path):
            quoted(path)
        }
    }

    /// Single-quote wrapping with '"'"' for an embedded single quote.
    public static func quoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }
}

/// The ask-the-user extension (`Extensions/shepherd-ask.ts`): one tool, `ask_user`, whose question
/// pi's native dialog carries to the thread's question dock and Needs you. Installed with the pi
/// home's other files (`PiHome.install`, outside extensions/ so pi never discovers a second copy)
/// and loaded only by the pi of an agent someone can answer: a thread's or a design's, never an
/// automation run's or a native subagent's (the children extension strips `SHEPHERD_` variables).
public enum AskExtension {
    static let fileName = "shepherd-ask.ts"
    /// `1` turns the extension on; without it the file registers nothing.
    public static let environmentKey = "SHEPHERD_EXT_ASK"

    public static func path(in home: PiHome) -> String {
        home.directory.appendingPathComponent(fileName).path
    }

    @discardableResult
    static func install(in home: PiHome) throws -> URL {
        let path = home.directory.appendingPathComponent(fileName)
        try PiHome.write(Data(EmbeddedExtensions.source(fileName).utf8), to: path, mode: 0o600)
        return path
    }
}
