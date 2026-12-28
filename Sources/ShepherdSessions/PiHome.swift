import Darwin
import Foundation
import Security

/// Shepherd's own pi home, `<support directory>/pi`: the `PI_CODING_AGENT_DIR` of every pi
/// Shepherd starts, holding its settings, sign-ins, models, sessions, and `bin/pi`, the launcher
/// every launch goes through. Nothing in it is the user's own pi, and nothing Shepherd writes
/// goes anywhere else.
///
/// `install()` writes Shepherd's files whenever they differ, the way the embedded extensions are
/// installed: the launcher, `restore-env.sh` (which gives an agent's shell commands back the
/// variables the launcher set aside), the marker that names this folder as Shepherd's, and
/// Shepherd's keys in `settings.json`, which pi writes too.
public struct PiHome: Equatable, Sendable {
    /// The folder: `PI_CODING_AGENT_DIR`.
    public let directory: URL
    /// What the launcher execs.
    private let initialEngine: PiEngine
    public var engine: PiEngine {
        #if SHEPHERD_MANAGED_ENGINES
        if let root = initialEngine.managedRoot {
            return PiEngine.managed(root: root)
        }
        #endif
        return initialEngine
    }
    /// The user's home folder as pi sees it (`HOME`): pi also reads skills from its
    /// `.agents/skills`, which Shepherd's settings exclude (`userSkillsExclusions`).
    public let userHome: String

    public init(directory: URL, engine: PiEngine, userHome: String = PiHome.environmentHome) {
        self.directory = directory.standardizedFileURL
        self.initialEngine = engine
        self.userHome = userHome
    }

    /// `HOME`, as the agents' pi inherits it, else the account's home folder.
    public static var environmentHome: String {
        ProcessInfo.processInfo.environment["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory()
    }

    /// `<home>/bin/pi`, the launcher. pi puts `<home>/bin` first on its bash tool's PATH, so a
    /// bare `pi` an agent types reaches it too.
    public var launcher: URL { directory.appendingPathComponent("bin/pi") }
    /// Sourced before every command an agent's bash tool runs (`shellCommandPrefix`).
    public var restoreEnv: URL { directory.appendingPathComponent("restore-env.sh") }
    public var settings: URL { directory.appendingPathComponent("settings.json") }
    /// Settings ▸ Skills: Shepherd's skills, beside this home in the support folder, which every harness reads. pi reads them
    /// through its settings' `skills` list; its own `<home>/skills` is pi's and nothing of Shepherd's is kept there.
    public var sharedSkills: URL {
        directory.deletingLastPathComponent().appendingPathComponent("skills/installed", isDirectory: true)
    }
    /// Agents ▸ Subagents: Shepherd's subagent profiles, beside this home (`SHEPHERD_SUBAGENTS_DIR` for pi's children extension).
    public var sharedSubagents: URL {
        directory.deletingLastPathComponent().appendingPathComponent("agents", isDirectory: true)
    }
    /// PEM of every certificate the Mac's keychain trusts (a private CA for an internal proxy or
    /// MCP server), exported so Node — which trusts only its own bundled CAs — can trust it too
    /// (`launcherScript`, `PiLaunch.clearedEnvironment`). Missing, or empty, when the keychain
    /// holds none.
    public var keychainCertificatesFile: URL { directory.appendingPathComponent("keychain-certificates.pem") }
    public var sessions: URL { directory.appendingPathComponent("sessions", isDirectory: true) }
    /// `<home>/sessions/--<cwd>--`, pi's own name for a project's session folder.
    public func sessionDirectory(forCwd cwd: String) -> URL {
        sessions.appendingPathComponent(PiSessionFolder.name(forCwd: cwd), isDirectory: true)
    }
    /// Names this folder as Shepherd's pi home, so anyone finding it knows Shepherd writes it
    /// and standalone pi never reads it.
    public var marker: URL { directory.appendingPathComponent(Self.markerName) }
    public static let markerName = ".shepherd-pi-home"

    /// The prefix the launcher keeps each set-aside variable under, and the list of their names.
    /// Not `SHEPHERD_`: the children extension drops those from a child's environment.
    public static let stashPrefix = "_SHEPHERD_STASH_"
    public static let stashNamesKey = "_SHEPHERD_STASH_NAMES"

    /// pi's own subcommands that install, remove or update packages, or change its config: the
    /// launcher refuses them, because Shepherd's pi changes only through Shepherd.
    public static let refusedSubcommands = ["install", "remove", "uninstall", "update", "config"]

    /// `pi mcp add` and `pi mcp remove` write `<home>/mcp.json`, which Shepherd derives from
    /// Settings ▸ MCP servers' file and rewrites whenever it differs, so they are refused too.
    /// `list`, `login` and `logout` are what Settings runs (`PiLaunch.mcp`).
    public static let refusedMCPSubcommands = ["add", "remove"]

    /// pi's own MCP servers, derived from the user's file: `<home>/mcp.json`.
    public var mcpConfig: URL { directory.appendingPathComponent("mcp.json") }

    /// The variable listing the names of the secret variables in an agent's pi environment
    /// (`SHEPHERD_MCP_SECRET_*`), space separated, so `restore-env.sh` can unset them without a fork.
    public static let mcpSecretNamesKey = "SHEPHERD_MCP_SECRETS"
    public static let mcpSecretPrefix = "SHEPHERD_MCP_SECRET_"

    /// What an agent's environment holds that nothing it starts on its own behalf may inherit (its
    /// socket, identity, extension switches, MCP secrets, Shepherd's pi): blanked for terminals
    /// (`ShellIntegration`), hooks (`HookTester`, and `AGENT_ONLY_ENV` in `shepherd-hooks.ts`,
    /// which also drops every `SHEPHERD_MCP_SECRET_*`).
    public static let agentOnlyEnvironment = [
        "SHEPHERD_AGENT_ID", "SHEPHERD_SOCKET", "SHEPHERD_EXT_STATUS",
        "SHEPHERD_EXT_PANES", "SHEPHERD_EXT_BROWSER", "SHEPHERD_COMPUTER_USE", "SHEPHERD_COMPUTER_USE_HOME", "SHEPHERD_NEEDS_NAME", "SHEPHERD_TEXT_GENERATION_MODELS", "SHEPHERD_AUTOMATION",
        "SHEPHERD_MODEL", "SHEPHERD_INSTRUCTIONS_DIR", "SHEPHERD_SUGGEST_FILES",
        "SHEPHERD_EXT_VISION", "SHEPHERD_VISION_MODELS", "SHEPHERD_VISION_COMMAND", "SHEPHERD_PI_VISION_COMMAND",
        "SHEPHERD_MCP_EXECUTABLE", "SHEPHERD_EXT_MCP_PROJECT", "SHEPHERD_PARENT_PROJECT", "SHEPHERD_PARENT_EXCLUDE", "SHEPHERD_MCP_SECRETS", "SHEPHERD_PI_EXECUTABLE", "SHEPHERD_DESIGN_REFS", "SHEPHERD_DESIGN_TOOLS", "SHEPHERD_EXT_SERVICE_TIER", "SHEPHERD_EXT_ANSWER_STYLE", "SHEPHERD_COMMAND_LIMIT_SECONDS", "SHEPHERD_EXT_CONTEXT", "SHEPHERD_DEFER_TOOLS", "SHEPHERD_THREADS_START_THREADS", "SHEPHERD_HARNESSES", "SHEPHERD_SUBAGENTS_DIR", "SHEPHERD_HOOKS_DIR",
        "SHEPHERD_HOOKS_HOME", "SHEPHERD_OWNED_THREAD", "SHEPHERD_OWNED_BASH", "SHEPHERD_ORCHESTRATOR",
        "PI_CODING_AGENT_DIR", "PI_CODING_AGENT_SESSION_DIR", "PI_PACKAGE_DIR", "PI_OFFLINE",
    ]

    /// `environment` without `agentOnlyEnvironment` and the MCP secret values.
    public static func withoutAgentOnly(_ environment: [String: String]) -> [String: String] {
        environment.filter { !agentOnlyEnvironment.contains($0.key) && !$0.key.hasPrefix(mcpSecretPrefix) }
    }

    /// The variables the launcher pins, after setting aside every `PI_*`, `JITI_*`, `NODE_*` and
    /// `OPENSSL_CONF` it was started with.
    public var pins: [(String, String)] {
        var pins = [("PI_CODING_AGENT_DIR", directory.path)]
        if let package = engine.packageDirectory { pins.append(("PI_PACKAGE_DIR", package)) }
        pins += [("PI_OFFLINE", "1"), ("PI_SKIP_VERSION_CHECK", "1"), ("PI_TELEMETRY", "0")]
        return pins
    }

    private var adapterDirectory: URL { directory.appendingPathComponent("bin/shepherd-pi", isDirectory: true) }

    // MARK: The launcher

    /// `bin/pi`. It runs under `zsh -f`, so no startup file runs between it and pi, and in order:
    /// sets aside and unsets the environment's `PI_*`, `JITI_*`, `NODE_*` and `OPENSSL_CONF`
    /// (putting `NODE_EXTRA_CA_CERTS` back, for corporate CAs, else falling back to
    /// `keychainCertificatesFile` when the user set none and it isn't empty, so Node trusts the
    /// private CAs the Mac's keychain trusts), exports the pins, refuses `refusedSubcommands`,
    /// and execs the engine, or says it's missing and exits 127.
    public var launcherScript: String {
        let engine = self.engine
        let q = PiLaunch.quoted
        var script = """
            #!/bin/zsh -f
            # Shepherd's pi. Shepherd writes this file (Sources/ShepherdSessions/PiHome.swift) and rewrites it
            # whenever it differs. Every pi Shepherd starts, and every `pi` its agents type, runs through it:
            # it sets aside the pi, jiti and Node variables it was started with (restore-env.sh gives them back
            # to an agent's shell commands), pins Shepherd's own, and starts the pi that ships inside Shepherd.
            # The pi in your terminal is your own, and this changes nothing of it.
            zmodload zsh/parameter
            unset -m '\(Self.stashPrefix)*'
            typeset -a _shepherd_names
            for _shepherd_name in ${(k)parameters}; do
              [[ ${parameters[$_shepherd_name]} == *export* && $_shepherd_name == (PI_*|JITI_*|NODE_*|OPENSSL_CONF) ]] || continue
              _shepherd_names+=($_shepherd_name)
            done
            for _shepherd_name in $_shepherd_names; do
              export "\(Self.stashPrefix)$_shepherd_name=${(P)_shepherd_name}"
              unset $_shepherd_name
            done
            export \(Self.stashNamesKey)="${_shepherd_names[*]}"
            if (( ${+\(Self.stashPrefix)NODE_EXTRA_CA_CERTS} )); then
              export NODE_EXTRA_CA_CERTS="$\(Self.stashPrefix)NODE_EXTRA_CA_CERTS"
            elif [[ -s \(q(keychainCertificatesFile.path)) ]]; then
              export NODE_EXTRA_CA_CERTS=\(q(keychainCertificatesFile.path))
            fi
            unset _shepherd_name _shepherd_names

            """
        for (key, value) in pins { script += "export \(key)=\(q(value))\n" }
        script += """
            case ${1-} in
              (\(Self.refusedSubcommands.joined(separator: "|")))
                # `update --models` alone refreshes pi.dev's catalog overlay into this home's
                # models-store.json (PiModelCatalog.refresh); it installs and changes nothing else.
                if [[ $1 != update || $# -ne 2 || $2 != --models ]]; then
                  print -r -u2 -- "pi $1: Shepherd's pi changes only through Shepherd (Settings ▸ Pi). The pi in your terminal is unaffected."
                  exit 2
                fi ;;
              (mcp)
                case ${2-} in
                  (\(Self.refusedMCPSubcommands.joined(separator: "|")))
                    print -r -u2 -- "pi mcp $2: Shepherd's MCP servers change only in Settings ▸ MCP servers. The pi in your terminal is unaffected."
                    exit 2 ;;
                esac ;;
            esac

            """
        // Managed and bundled engines use the same SDK facade; test overrides own their CLI.
        let command = engine.packageDirectory == nil || engine.command.count != 2 ? engine.command : [
            engine.command.first ?? "", adapterDirectory.appendingPathComponent("cli.mjs").path
        ]
        let executable = command.first ?? ""
        var checks = ["! -x \(q(executable))"]
        for file in Set(command.dropFirst() + engine.command.dropFirst()).sorted() { checks.append("! -f \(q(file))") }
        script += "if [[ \(checks.joined(separator: " || ")) ]]; then\n"
        script += "  print -r -u2 -- \(q("pi: Shepherd's pi engine is missing: \(engine.command.joined(separator: " ")). Reinstall Shepherd."))\n"
        script += "  exit 127\nfi\n"
        // A subcommand is pi's only when it is the first argument, so `pi mcp list` gets no `-e` before it.
        script += """
            # A Bash call grants print subprocesses a private, bounded child connection,
            # never the host socket or MCP credentials. No endpoint means normal standalone pi.
            for _shepherd_arg in "$@"; do
              if [[ $_shepherd_arg == -p || $_shepherd_arg == --print ]]; then
                if [[ ${SHEPHERD_CLI_DENIED-} == 1 ]]; then
                  print -r -u2 -- 'pi: Nested Pi subprocesses are not allowed'
                  exit 1
                fi
                if [[ -n ${SHEPHERD_CLI_SOCKET-} ]]; then
                  [[ -f ${SHEPHERD_CLI_CLIENT-} ]] || { print -r -u2 -- 'pi: Calling Bash scope is unavailable'; exit 1; }
                  exec \(PiLaunch.word(engine.node)) "$SHEPHERD_CLI_CLIENT" "$SHEPHERD_CLI_SOCKET" "$@"
                fi
              fi
            done

            """
        if engine.packageDirectory != nil, engine.command.count == 2, let helper = ThreadMCP.executablePath {
            script += """
                export SHEPHERD_MCP_EXECUTABLE=\(q(helper))
                if [[ ${1-} == mcp ]]; then
                  shift
                  (( $# )) || { print -r -u2 -- 'Usage: pi mcp list|login|logout'; exit 2; }
                  exec "$SHEPHERD_MCP_EXECUTABLE" --thread-mcp "$@"
                fi

                """
        }
        script += "exec \(command.map(q).joined(separator: " ")) \"$@\"\n"
        return script
    }

    /// `restore-env.sh`, sourced by the bash tool's shell (bash, or zsh) before each command:
    /// unsets the pins (and `NODE_EXTRA_CA_CERTS`, which the launcher may have set to
    /// `keychainCertificatesFile` and isn't one of the pins) and exports each variable the
    /// launcher set aside, as it was. It also unsets the MCP secrets Shepherd handed pi in its
    /// environment (`mcpSecretNamesKey` lists them), which only pi's MCP servers are to read.
    public var restoreEnvScript: String {
        """
        # Shepherd's pi: gives an agent's shell commands back the pi, jiti and Node variables its
        # launcher (bin/pi) set aside. Shepherd writes this file and rewrites it whenever it differs.
        unset \(pins.map(\.0).joined(separator: " ")) NODE_EXTRA_CA_CERTS
        for _shepherd_name in $(printf '%s\\n' "${\(Self.stashNamesKey)-}"); do
          case $_shepherd_name in (''|*[!A-Za-z0-9_]*) continue ;; esac
          eval "export $_shepherd_name=\\"\\${\(Self.stashPrefix)$_shepherd_name}\\""
        done
        [ ! -r "${\(CommandEnvironment.key)-}" ] || . "$\(CommandEnvironment.key)"
        for _shepherd_name in $(printf '%s\\n' "${\(Self.mcpSecretNamesKey)-}"); do
          case $_shepherd_name in (''|*[!A-Za-z0-9_]*) continue ;; esac
          unset "$_shepherd_name"
        done
        unset _shepherd_name \(Self.mcpSecretNamesKey)
        export PATH=\(PiLaunch.quoted(launcher.deletingLastPathComponent().path)):"$PATH"

        """
    }

    /// What the bash tool runs before each command (pi joins it to the command with a newline).
    public var shellCommandPrefix: String { ". \(PiLaunch.quoted(restoreEnv.path))" }

    static let markerText = "This folder is Shepherd's own pi home. Shepherd writes it; the pi in your terminal never reads it.\n"

    // MARK: Installing

    /// Writes Shepherd's files into the home, each only when it differs, and Shepherd's keys into
    /// `settings.json`. Blocking (it may wait for pi's settings lock): call it off the main thread.
    /// Returns what it couldn't do that pi should know about, for the log.
    @discardableResult
    public func install() throws -> [String] {
        let files = FileManager.default
        try files.createDirectory(at: directory.appendingPathComponent("bin", isDirectory: true), withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        chmod(directory.path, 0o700)
        // A link in the home would carry the launcher somewhere else, such as the user's own pi.
        let bin = launcher.deletingLastPathComponent().path
        guard Self.isInside(Self.canonical(bin), Self.canonical(directory.path)) else {
            throw PiHomeError("\(bin) leads outside Shepherd's pi home, so Shepherd won't write its launcher there")
        }
        if engine.packageDirectory != nil && engine.command.count == 2 {
            try files.createDirectory(at: adapterDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard Self.isInside(Self.canonical(adapterDirectory.path), Self.canonical(bin)) else {
                throw PiHomeError("Shepherd's Pi adapter leads outside its launcher directory")
            }
            for module in ["cli", "main", "history", "mcp", "provider", "recovery", "resources", "resource-watch", "rpc"] {
                let file = module + ".mjs"
                try Self.write(EmbeddedExtensions.data(file), to: adapterDirectory.appendingPathComponent(file), mode: 0o600)
            }
        }
        try ServiceTierExtension.install(in: self)
        try AnswerStyleExtension.install(in: self)
        try GoalExtension.install(in: self)
        try AskExtension.install(in: self)
        try HooksExtension.install(in: self)
        try files.createDirectory(at: sharedSkills, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Self.write(Data(Self.markerText.utf8), to: marker, mode: 0o644)
        try Self.write(Data(restoreEnvScript.utf8), to: restoreEnv, mode: 0o644)
        try Self.write(Data(launcherScript.utf8), to: launcher, mode: 0o755)
        createEmptyFirstBootFiles()
        refreshKeychainCertificates()
        return try PiSettingsFile(url: settings).updateTakingTheLockOnlyToWrite { settings in
            var notes: [String] = []
            settings["shellCommandPrefix"] = shellCommandPrefix
            // pi reads skills from `$HOME/.agents/skills` besides its own home; Shepherd's pi reads
            // only its home, so a `!` filter in its skills list turns that folder off.
            var skills = settings["skills"] as? [Any] ?? []
            if !skills.contains(where: { $0 as? String == sharedSkills.path }) { skills.append(sharedSkills.path) }
            // Keep exclusions last on the first install as well as subsequent launches.
            settings["skills"] = Self.excludingUserSkills(skills, home: userHome)
            // A user-scope package missing from <home>/npm makes pi load the user's global npm
            // install, even offline; packages come to Shepherd's pi only as imported extensions.
            if settings.removeValue(forKey: "packages") != nil {
                notes.append("Removed `packages` from Shepherd's pi settings: Shepherd's pi loads no pi packages.")
            }
            settings["extensions"] = Self.disablingBuiltIns(settings["extensions"])
            settings["cacheWarming"] = Self.cacheWarming(settings["cacheWarming"])
            return notes
        }
    }

    /// Before Shepherd owned its skills they were kept in `<home>/skills`: move each folder there to `sharedSkills`, once. A name
    /// already in `sharedSkills` keeps that one and leaves pi's where it was. Returns the names that stayed behind.
    @discardableResult
    public func moveSkillsToShepherd() throws -> [String] {
        try Self.move(directory.appendingPathComponent("skills", isDirectory: true), into: sharedSkills, hidden: false)
    }

    /// The same for subagent profiles, from `<home>/agents`, with the marker that says the defaults were written (so a default
    /// someone deleted isn't written again).
    @discardableResult
    public func moveSubagentsToShepherd() throws -> [String] {
        try Self.move(directory.appendingPathComponent("agents", isDirectory: true), into: sharedSubagents, hidden: true)
    }

    /// Moves each entry of `old` into `new` unless `new` has one by that name, then removes `old` if nothing is left in it.
    /// Never follows a link in place of either folder. Returns the names that stayed.
    static func move(_ old: URL, into new: URL, hidden: Bool) throws -> [String] {
        let files = FileManager.default
        guard (try? old.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
              let names = try? files.contentsOfDirectory(atPath: old.path) else { return [] }
        guard !names.isEmpty else { try? files.removeItem(at: old); return [] }
        try files.createDirectory(at: new, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard (try? new.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else {
            throw PiHomeError("\(new.path) is a link, so Shepherd won't move anything into it")
        }
        var stayed: [String] = []
        for name in names.sorted() where hidden || !name.hasPrefix(".") {
            let target = new.appendingPathComponent(name)
            if files.fileExists(atPath: target.path) { stayed.append(name); continue }
            try files.moveItem(at: old.appendingPathComponent(name), to: target)
        }
        if (try? files.contentsOfDirectory(atPath: old.path))?.allSatisfy({ !hidden && $0.hasPrefix(".") }) == true { try? files.removeItem(at: old) }
        return stayed
    }

    /// Writes pi's `mcp.json`: by temp file and rename, so pi never reads half of it
    /// and a link left in its place is replaced, not followed; 0600, and only when it differs.
    public func installMCPConfig(_ data: Data) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Self.write(data, to: mcpConfig, mode: 0o600)
    }

    // MARK: pi's built-in extensions

    /// The built-in extensions pi 1.0 loads in every session that Shepherd's pi leaves off: its own
    /// MCP support (it would read `<home>/mcp.json`, and the `.shepherd/mcp.json` of any trusted
    /// project, start those servers beside Settings ▸ MCP servers' and add `/mcp`, `codemode` and
    /// an `mcp_servers` section to every prompt), and the codemode and tool-search extensions
    /// that MCP switches on. Shepherd's own MCP extension manages the servers (docs/pi-engine.md ›
    /// MCP, tool search and codemode). pi's switch is `-builtin:<name>` in the `extensions` setting
    /// (docs/settings.md › Resources). `llama.cpp`, the fourth built-in, is a provider pi has
    /// always shipped, and stays.
    public static let disabledBuiltIns = ["mcp", "codemode", "tool-search"]

    /// `entries` (the `extensions` list pi reads, as settings.json holds it) with `-builtin:<name>`
    /// for each of `disabledBuiltIns` that no entry already names: an entry naming one, in any
    /// form (`+builtin:mcp` is how a person turns one back on), is theirs and stays as it is.
    /// Every other entry stays, in order.
    static func disablingBuiltIns(_ entries: Any?) -> [Any] {
        var kept = entries as? [Any] ?? []
        let named = Set(kept.compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespaces) })
        for name in disabledBuiltIns where !["builtin:", "+builtin:", "-builtin:"].contains(where: { named.contains($0 + name) }) {
            kept.append("-builtin:\(name)")
        }
        return kept
    }

    /// pi 1.5 warms prompt caches between runs by default (`"idle"`), which spends tokens on agents
    /// nobody is using. Shepherd's pi keeps 1.0's `"streaming"` unless the settings already hold a value.
    static func cacheWarming(_ value: Any?) -> Any { value ?? "streaming" }

    /// Whether an `extensions` entry names one of pi's built-in extensions (`builtin:mcp`, with a
    /// leading `+` or `-`) rather than a file, so it is not an extension someone installed.
    public static func namesBuiltIn(_ entry: String) -> Bool {
        let text = entry.trimmingCharacters(in: .whitespaces)
        return ["builtin:", "+builtin:", "-builtin:"].contains { text.hasPrefix($0) }
    }

    // MARK: ~/.agents/skills

    /// The `skills` filters that turn off pi's `$HOME/.agents/skills` (pi: core/package-manager.js,
    /// `addAutoDiscoveredResources`, which adds that folder's skills for every session and enables
    /// each unless a `!` pattern in the global `skills` matches its absolute path). One for `home`
    /// as pi builds the path (`HOME` as it is, never resolved), and one for its real path when that
    /// differs. Glob characters in the path are escaped for minimatch.
    public static func userSkillsExclusions(home: String) -> [String] {
        var homes = [(home as NSString).standardizingPath]
        let real = canonical(home)
        if real != homes[0] { homes.append(real) }
        return homes.map { "!" + globEscaped($0 == "/" ? "" : $0) + "/.agents/skills/**" }
    }

    /// `entries` (the `skills` list pi reads, as settings.json holds it) with Shepherd's exclusions
    /// for `home`, replacing any it wrote for another home; every other entry stays, in order.
    static func excludingUserSkills(_ entries: Any?, home: String) -> [Any] {
        let own = userSkillsExclusions(home: home)
        var kept = (entries as? [Any] ?? []).filter { entry in
            guard let text = entry as? String else { return true }
            return !(text.hasPrefix("!") && text.hasSuffix("/.agents/skills/**"))
        }
        kept += own as [Any]
        return kept
    }

    /// `path` with minimatch's special characters escaped, so it matches only itself.
    static func globEscaped(_ path: String) -> String {
        var out = ""
        for c in path {
            if "\\*?[]{}()!+@#".contains(c) { out.append("\\") }
            out.append(c)
        }
        return out
    }

    /// pi creates these with `{}` on its first boot, under any probe running then; create
    /// them first so a cold home's launch identity is stable. Only when absent, only empty,
    /// never touching a present file — and never failing the install when the home is read-only.
    private func createEmptyFirstBootFiles() {
        for name in ["auth.json", "models-store.json"] {
            let path = directory.appendingPathComponent(name).path
            let fd = open(path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            guard fd >= 0 else { continue }
            _ = "{}".withCString { Darwin.write(fd, $0, 2) }
            close(fd)
        }
    }

    /// Writes `data` to `url` by temp file and rename, unless it already holds exactly that with
    /// `mode`.
    static func write(_ data: Data, to url: URL, mode: mode_t) throws {
        var info = stat()
        if lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_mode & 0o7777 == mode,
           (try? Data(contentsOf: url)) == data { return }
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
        try data.write(to: temporary)
        chmod(temporary.path, mode)
        guard rename(temporary.path, url.path) == 0 else {
            let error = String(cString: strerror(errno))
            try? FileManager.default.removeItem(at: temporary)
            throw PiHomeError("Couldn't write \(url.path): \(error)")
        }
    }

    // MARK: Keychain certificates

    /// PEM of every non-denied certificate in `certificates`, each `SecCertificateCopyData`
    /// DER paired with whether its trust settings deny it. A small pure function so a unit test
    /// can check the PEM shape and the denied-cert filter without touching the keychain.
    static func keychainCertificatesPEM(from certificates: [(der: Data, denied: Bool)]) -> Data {
        var text = ""
        for certificate in certificates where !certificate.denied {
            let base64 = certificate.der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
            text += "-----BEGIN CERTIFICATE-----\n\(base64)\n-----END CERTIFICATE-----\n"
        }
        return Data(text.utf8)
    }

    /// How often a host reads the trusted roots again. Reading them asks the system's trust service about each
    /// certificate, which a busy Mac answers slowly, and every thread's start did it.
    static let trustedRootsInterval: Duration = .seconds(5 * 60)
    static let trustedRoots = TrustedRoots()
    /// Where the certificates of the home whose file is `file` are read from; tests count the reads.
    nonisolated(unsafe) static var readKeychainCertificates: (_ file: URL) -> [(der: Data, denied: Bool)] = { _ in keychainCertificates() }

    /// Makes `keychainCertificatesFile` from the system's trust settings when this process hasn't, or not for `trustedRootsInterval`.
    /// The first call waits for the file (the launcher reads it); later ones use the file as it is and, once it is old, make a
    /// fresh one off their path, which the next launch has.
    func refreshKeychainCertificates() {
        let file = keychainCertificatesFile
        Self.trustedRoots.refresh(for: file, interval: Self.trustedRootsInterval) {
            let pem = Self.keychainCertificatesPEM(from: Self.readKeychainCertificates(file))
            if pem.isEmpty {
                try? FileManager.default.removeItem(at: file)
            } else {
                try? Self.write(pem, to: file, mode: 0o644)
            }
        }
    }

    /// When each home's `keychainCertificatesFile` was last made from the system's trust settings, in this process.
    final class TrustedRoots: @unchecked Sendable {
        private final class Home {
            let firstRead = NSLock()
            var last: ContinuousClock.Instant?
            var refreshing = false
        }

        private let lock = NSLock()
        private var homes: [String: Home] = [:]

        func refresh(for file: URL, interval: Duration, now: ContinuousClock.Instant = .now,
                     later: (@escaping @Sendable () -> Void) -> Void = { DispatchQueue.global(qos: .utility).async(execute: $0) },
                     _ make: @escaping @Sendable () -> Void) {
            let home = lock.withLock { () -> Home in
                if let known = homes[file.path] { return known }
                let made = Home()
                homes[file.path] = made
                return made
            }
            if lock.withLock({ home.last }) == nil {
                // Whoever is first makes it, and a start that comes meanwhile waits for it.
                home.firstRead.lock()
                defer { home.firstRead.unlock() }
                guard lock.withLock({ home.last }) == nil else { return }
                make()
                lock.withLock { home.last = now }
                return
            }
            let due = lock.withLock { () -> Bool in
                guard !home.refreshing, let last = home.last, last.duration(to: now) >= interval else { return false }
                home.refreshing = true
                home.last = now
                return true
            }
            guard due else { return }
            later { [lock] in
                make()
                lock.withLock { home.refreshing = false }
            }
        }
    }

    /// Every certificate that carries trust settings in the user or admin domain
    /// (`SecTrustSettingsCopyCertificates`, the domains a person's own or an admin-pushed private
    /// root lands in — never `.system`, Apple's own roots, which Node already ships), with
    /// whether that domain's trust settings deny it (`SecTrustSettingsCopyTrustSettings`).
    static func keychainCertificates() -> [(der: Data, denied: Bool)] {
        var found: [(der: Data, denied: Bool)] = []
        for domain: SecTrustSettingsDomain in [.user, .admin] {
            var certificatesRef: CFArray?
            guard SecTrustSettingsCopyCertificates(domain, &certificatesRef) == errSecSuccess,
                  let certificates = certificatesRef as? [SecCertificate] else { continue }
            for certificate in certificates {
                guard let data = SecCertificateCopyData(certificate) as Data? else { continue }
                found.append((der: data, denied: isDenied(certificate, domain: domain)))
            }
        }
        return found
    }

    /// Whether `domain`'s trust settings for `certificate` explicitly deny it. An empty or
    /// missing trust-settings array is Apple's convention for "trust for everything this
    /// certificate can sign", not a denial.
    private static func isDenied(_ certificate: SecCertificate, domain: SecTrustSettingsDomain) -> Bool {
        var settingsRef: CFArray?
        guard SecTrustSettingsCopyTrustSettings(certificate, domain, &settingsRef) == errSecSuccess,
              let settings = settingsRef as? [[String: Any]] else { return false }
        return settings.contains { setting in
            guard let raw = setting[kSecTrustSettingsResult as String] as? UInt32 else { return false }
            return SecTrustSettingsResult(rawValue: raw) == .deny
        }
    }

    // MARK: Paths

    /// The path as it resolves on disk: `realpath` of its deepest existing ancestor, with the
    /// rest appended, so a folder that doesn't exist yet still resolves through a symlinked parent.
    public static func canonical(_ path: String) -> String {
        var existing = (path as NSString).standardizingPath
        var rest: [String] = []
        while !existing.isEmpty {
            if let resolved = realpath(existing, nil) {
                defer { free(resolved) }
                return ([String(cString: resolved)] + rest.reversed()).joined(separator: "/")
            }
            rest.append((existing as NSString).lastPathComponent)
            let parent = (existing as NSString).deletingLastPathComponent
            if parent == existing { break }
            existing = parent
        }
        return (path as NSString).standardizingPath
    }

    /// Whether `path` is `root` or inside it, both already canonical.
    public static func isInside(_ path: String, _ root: String) -> Bool {
        path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }

    /// Whether `path` resolves inside this home.
    public func contains(_ path: String) -> Bool {
        Self.isInside(Self.canonical(path), Self.canonical(directory.path))
    }
}

struct PiHomeError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// One of pi's JSON files in Shepherd's home that pi writes too: `settings.json` (the TUI's
/// `/settings`, a first `/login`), `auth.json` (sign-ins and refreshes), `trust.json`. Shepherd
/// changes it read-modify-write, under pi's own lock (proper-lockfile's `<file>.lock` folder,
/// stale after 10 s), by temp file and rename, and only when its keys differ.
struct PiSettingsFile {
    let url: URL
    /// How long a write waits for pi to let go of the lock.
    var patience: TimeInterval = 5
    /// The file's permissions once written (`auth.json` and `settings.json` are private to the user).
    var mode: mode_t = 0o600
    /// proper-lockfile's default: a lock this old is abandoned.
    static let stale: TimeInterval = 10

    /// `update` for a `change` that is a pure function of the settings and usually finds nothing to change (every thread's start
    /// checks Shepherd's keys): when it finds none in the file as it is, the lock is never taken. Taking it makes and removes a
    /// folder in pi's home, which the fleet's watcher of that home reads as a change and answers with a scan of everything it syncs.
    func updateTakingTheLockOnlyToWrite(_ change: (inout [String: Any]) throws -> [String]) throws -> [String] {
        if let data = try? Data(contentsOf: url), !data.isEmpty,
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            var settings = object
            let notes = try change(&settings)
            if NSDictionary(dictionary: object).isEqual(to: settings) { return notes }
        }
        return try update(change)
    }

    /// Applies `change`, and writes the file only when that changed it. A file that isn't a JSON
    /// object is left as it is. Returns `change`'s notes.
    func update(_ change: (inout [String: Any]) throws -> [String]) throws -> [String] {
        try withLock {
            var settings: [String: Any] = [:]
            if let data = try? Data(contentsOf: url), !data.isEmpty {
                guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    return ["Shepherd's pi's \(url.lastPathComponent) (\(url.path)) isn't a JSON object, so Shepherd left it as it is."]
                }
                settings = object
            }
            let before = NSDictionary(dictionary: settings)
            let notes = try change(&settings)
            guard !before.isEqual(to: settings) || !FileManager.default.fileExists(atPath: url.path) else { return notes }
            var data = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            data.append(UInt8(ascii: "\n"))
            try PiHome.write(data, to: url, mode: mode)
            return notes
        }
    }

    /// Replaces the file with `data`, under the lock, by temp file and rename.
    func replace(with data: Data) throws {
        try withLock { try PiHome.write(data, to: url, mode: mode) }
    }

    private func withLock<T>(_ body: () throws -> T) throws -> T {
        let folder = PiHome.canonical(url.deletingLastPathComponent().path)
        let lock = folder + "/" + url.lastPathComponent + ".lock"
        let deadline = Date().addingTimeInterval(patience)
        while mkdir(lock, 0o777) != 0 {
            guard errno == EEXIST else { throw PiHomeError("Couldn't lock \(url.path): \(String(cString: strerror(errno)))") }
            var info = stat()
            if stat(lock, &info) == 0, Date().timeIntervalSince1970 - Double(info.st_mtimespec.tv_sec) > Self.stale {
                rmdir(lock)
                continue
            }
            guard Date() < deadline else { throw PiHomeError("pi held \(url.lastPathComponent)'s lock too long") }
            usleep(25_000)
        }
        defer { rmdir(lock) }
        return try body()
    }
}
