import Foundation

/// Settings ▸ Tools ▸ MCP servers for a Kestrel thread: the servers a pi thread in the same folder would get, as
/// Kestrel's `--mcp` objects (`{"name","command","env","cwd"}` or `{"name","url","headers"}`, with `"tools"` and
/// `"timeout"`).
///
/// What pi would get is read from what its launch is handed (`MCPLaunch`): nil, or no `builtin:mcp`, is MCP off, and
/// its environment names the sources pi's extensions read, which are read here the same way: pi's derived
/// `<home>/mcp.json` (Settings' servers, with their on/off, chosen tools and Keychain references), the space's own
/// `.shepherd/mcp.json`, a repo's `.mcp.json` while that setting is on (`shepherd-mcp-project.ts`), an owned worktree's
/// space and a parent space's servers (`shepherd-mcp-parent.ts`), and a Goal loop's scope (`shepherd-loop-scope.ts`).
///
/// No value of a secret, header, environment variable or address is in an argument: each is in `environment`, and the
/// object refers to it with `${…}`, which Kestrel expands from its own environment as it starts the server.
///
/// A remote server pi would sign in with OAuth (one with no `Authorization` header) is `"auth":"host"`: Kestrel asks the
/// host for each request's sign-in, and the host answers from pi's own store, renewing it as pi does
/// (`KestrelMCPCredentials`, with what `signIns` says of the server). No token is in an argument or Kestrel's environment.
public enum KestrelMCP {
    /// The variables the servers' own values travel in. `MCPPiConfig.secretPrefix`, so a server pi's wrapper starts
    /// (`MCPPiConfig.shellWrapper`) unsets them, and Kestrel's shell tool never passes them on (their names say SECRET).
    static let valuePrefix = MCPPiConfig.secretPrefix + "_KESTREL"

    public struct Servers: Equatable, Sendable {
        /// One `--mcp` JSON object per server, by name.
        public var arguments: [String] = []
        /// The values the objects refer to: Keychain items and the servers' own values.
        public var environment: [String: String] = [:]
        /// The servers given, as Kestrel names them (`mcp__<name>__<tool>`).
        public var names: [String] = []
        /// A server neither a pi thread here nor this one runs, by name, with pi's words for why (a legacy SSE server).
        public var skipped: [String: String] = [:]
        /// The servers the host signs in to, as Kestrel names them: what pi keys and renews each one's sign-in by.
        public var signIns: [String: SignIn] = [:]
        /// The servers given from a repo's `.mcp.json`, by its names, with every tool.
        public var repo: Set<String> = []

        public init() {}
    }

    /// A remote server the host signs a Kestrel thread in to, as pi signs in its own (`KestrelMCPCredentials`).
    public struct SignIn: Equatable, Sendable {
        /// pi's name for the server (`linear`, `my-docs`), which its sign-in is kept under.
        public var name: String
        /// Its address, as pi's MCP has it.
        public var url: String
        /// Its `oauth` settings as JSON, when its source may give them (a repo's `.mcp.json` may not).
        public var oauth: String?
        /// The values its `oauth` settings may read: Settings' Keychain values.
        public var environment: [String: String]
        /// The space whose sign-ins a space's own server uses (`SHEPHERD_MCP_SPACE`).
        public var space: String?

        public init(name: String, url: String, oauth: String? = nil, environment: [String: String] = [:], space: String? = nil) {
            self.name = name
            self.url = url
            self.oauth = oauth
            self.environment = environment
            self.space = space
        }
    }

    /// One server as a source has it, in pi's form.
    struct Candidate {
        enum Source { case settings, space, repo, owned(root: String), parent, extensionServer }
        var name: String
        var entry: [String: Any]
        var source: Source
    }

    /// The servers for a thread in `cwd`. `loopStep` is the step of a Goal loop's thread (`SHEPHERD_LOOP_STEP`'s last part).
    public static func servers(launch: MCPLaunch?, piHome: URL, cwd: String, userHome: String, loopStep: String? = nil) -> Servers {
        guard let launch, launch.extensions.contains(MCPLaunch.builtIns[0]) || launch.extensions.contains("+builtin:mcp") else { return Servers() }
        return servers(environment: launch.environment, piHome: piHome, cwd: cwd, userHome: userHome, loopStep: loopStep)
    }

    /// Both harnesses resolve precedence, exclusions and the loop allowlist before starting any process.
    static func candidates(environment env: [String: String], piHome: URL, cwd: String, userHome: String,
                           registrations: [String: Any] = [:], projectTrusted: Bool = true) -> [Candidate] {
        var candidates: [Candidate] = []
        var taken = Set<String>()
        func add(_ servers: [String: Any], _ source: Candidate.Source, excluding excluded: [String] = []) {
            for name in servers.keys.sorted() where !excluded.contains(name) {
                guard let entry = servers[name] as? [String: Any], taken.insert(namespace(name)).inserted else { continue }
                candidates.append(Candidate(name: name, entry: entry, source: source))
            }
        }
        // pi's own configuration: the space's file wins over Settings' for a name.
        let home = PiLaunch.isHomeFolder(cwd, userHome: userHome)
        // An unapproved checkout must not even reserve a name ahead of its owning space.
        if projectTrusted && !home { add(serversIn(URL(fileURLWithPath: cwd).appendingPathComponent(".shepherd/mcp.json")), .space) }
        add(serversIn(piHome.appendingPathComponent("mcp.json")), .settings)
        // What the extensions register, never over pi's own configuration.
        if let owner = env["SHEPHERD_MCP_OWNING_SPACE"], let root = owningRoot(owner, checkout: env["SHEPHERD_MCP_WORKTREE_CWD"], cwd: cwd, userHome: userHome) {
            add(serversIn(URL(fileURLWithPath: root).appendingPathComponent(".shepherd/mcp.json")), .owned(root: root))
        }
        if let parent = env["SHEPHERD_PARENT_PROJECT"],
           let root = parentRoot(parent, standsIn: standsIn(owner: env["SHEPHERD_MCP_OWNING_SPACE"], checkout: env["SHEPHERD_MCP_WORKTREE_CWD"], cwd: cwd)),
           canonical(root) != canonical(userHome) {
            add(serversIn(URL(fileURLWithPath: root).appendingPathComponent(".shepherd/mcp.json")), .parent, excluding: excludedServers(env["SHEPHERD_PARENT_EXCLUDE"]))
        }
        if env["SHEPHERD_EXT_MCP_PROJECT"] == "1", let file = repoConfig(cwd) { add(serversIn(file), .repo) }

        // Extension registrations are transient and cannot shadow a configured server,
        // including an intentionally disabled one or a name with the same namespace.
        add(registrations, .extensionServer)
        guard let scope = loopScope(env[LoopScopeExtension.environmentKey]) else { return candidates }
        return candidates.filter { scope.servers.contains(namespace($0.name)) }
    }

    private static func servers(environment env: [String: String], piHome: URL, cwd: String, userHome: String, loopStep: String?) -> Servers {
        let candidates = candidates(environment: env, piHome: piHome, cwd: cwd, userHome: userHome)
        var out = Servers()
        var values: [String: String] = [:]
        let scope = loopScope(env[LoopScopeExtension.environmentKey])
        var built: [(name: String, object: [String: Any])] = []
        for candidate in candidates {
            switch translate(candidate, userHome: userHome, values: &values) {
            case .none: continue
            case .refused(let reason): out.skipped[candidate.name] = reason
            case .server(let object):
                var object = object
                // A step the loop doesn't write in is offered the server's tools, and its write tools are refused with
                // the loop's reason, as `shepherd-loop-scope.ts` refuses them in pi.
                if let scope, !scope.writes(loopStep) { object["readOnly"] = scope.readOnly }
                if object["auth"] as? String == "host" {
                    out.signIns[namespace(candidate.name)] = signIn(candidate, environment: env)
                }
                if case .repo = candidate.source, object["tools"] == nil, object["exclude"] == nil, object["readOnly"] == nil {
                    out.repo.insert(candidate.name)
                }
                built.append((candidate.name, object))
            }
        }
        // Keychain values the objects refer to, then the servers' own values.
        let secrets = env.filter { $0.key.hasPrefix(MCPPiConfig.secretPrefix) && !$0.key.hasPrefix(valuePrefix) }
        let all = secrets.keys.sorted() + values.keys.sorted()
        for (name, var object) in built {
            if var command = object["command"] as? [String] {
                // pi blanks Settings' Keychain values for a server it doesn't wrap; Kestrel's servers get none they don't name.
                let words = command.joined(separator: " ")
                var environment = object["env"] as? [String: String] ?? [:]
                for variable in all where !words.contains("${\(variable)}") && environment[variable] == nil { environment[variable] = "" }
                if !environment.isEmpty { object["env"] = environment }
                command[0] = MCPPiConfig.expandingHome(command[0], home: userHome)
                object["command"] = command
            }
            guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) else { continue }
            let json = String(decoding: data, as: UTF8.self)
            out.arguments.append(json)
            out.names.append(object["name"] as? String ?? name)
            for variable in secrets.keys where json.contains("${\(variable)}") { out.environment[variable] = secrets[variable] }
        }
        for (variable, value) in values where out.arguments.contains(where: { $0.contains("${\(variable)}") }) { out.environment[variable] = value }
        return out
    }

    // MARK: One server

    enum Translation {
        /// pi wouldn't run it either (off, or nothing to start).
        case none
        case refused(String)
        case server([String: Any])
    }

    static func translate(_ candidate: Candidate, userHome: String, values: inout [String: String]) -> Translation {
        let entry = candidate.entry, name = candidate.name
        if entry["enabled"] as? Bool == false || entry["disabled"] as? Bool == true { return .none }
        guard MCPPiConfig.isPiName(name) else { return .none }
        let fromSettings: Bool
        if case .settings = candidate.source { fromSettings = true } else { fromSettings = false }
        // Only Settings' file may refer to Shepherd's own variables (its Keychain values); a project's can't.
        func value(_ text: String) -> String {
            let settled = fromSettings ? text : withoutShepherdVariables(text)
            return hidden(settled, values: &values)
        }
        var object: [String: Any] = ["name": namespace(name)]
        if (entry["type"] as? String)?.lowercased() == "sse" {
            // pi's MCP runs no legacy SSE server: its configuration refuses one in its words, and a repo's is never
            // registered (`shepherd-mcp-project.ts`); Settings says it can't run (`MCPPiConfig`).
            if case .repo = candidate.source { return .none }
            return .refused("server \"\(name)\": legacy SSE transport is not supported; use the streamable HTTP URL")
        }
        let offered = tools(entry)
        if let list = offered.allowed { object["tools"] = list }
        if !offered.excluded.isEmpty { object["exclude"] = offered.excluded }
        let timeout = (entry["timeout"] as? Double).flatMap { $0 > 0 ? $0 : nil } ?? Double(MCPShepherdSettings.defaultTimeoutSeconds)
        object["timeout"] = timeout
        if let url = entry["url"] as? String {
            let headers = entry["headers"] as? [String: Any] ?? [:]
            let address = expanded(fromSettings ? url : withoutShepherdVariables(url), from: ProcessInfo.processInfo.environment)
            if let refusal = KestrelMCPCredentials.insecureHeader(address, names: Array(headers.keys)) {
                return .refused(refusal)
            }
            let signsInByHeader = headers.keys.contains { $0.caseInsensitiveCompare("Authorization") == .orderedSame }
            // pi signs in with OAuth to a remote server with no Authorization header nor provider `auth` of its own: so
            // does the host for Kestrel.
            if !signsInByHeader, entry["auth"] == nil { object["auth"] = "host" }
            object["url"] = value(url)
            var mapped: [String: String] = [:]
            for (key, raw) in headers { if let text = raw as? String { mapped[key] = value(text) } }
            if !mapped.isEmpty { object["headers"] = mapped }
            return .server(object)
        }
        guard let command = entry["command"] as? String, !command.trimmingCharacters(in: .whitespaces).isEmpty else { return .none }
        let args = (entry["args"] as? [Any] ?? []).compactMap { $0 as? String }
        var words = [command] + args
        var folder = (entry["cwd"] as? String).map { fromSettings ? $0 : withoutShepherdVariables($0) }
        // A folder that names a variable is expanded by the shell that starts the server, as a repo's is expanded for pi
        // (`shepherd-mcp-project.ts`); Kestrel starts the shell where a relative folder is relative to.
        let expandedFolder = folder?.contains("${") == true ? folder : nil
        if expandedFolder != nil { folder = nil }
        if !fromSettings {
            // A project's words may name variables, which the shell that starts the server expands, as pi's extension does.
            words = words.map(withoutShepherdVariables)
        }
        if expandedFolder != nil || (!fromSettings && words.contains(where: { $0.contains("${") })) {
            words = ["/bin/zsh"] + MCPPiConfig.shellWrapper(words: words, home: userHome, expands: true, folder: expandedFolder)
        }
        object["command"] = words
        var environment: [String: String] = [:]
        for (key, raw) in entry["env"] as? [String: Any] ?? [:] { if let text = raw as? String { environment[key] = value(text) } }
        if !environment.isEmpty { object["env"] = environment }
        if var folder {
            folder = MCPPiConfig.expandingHome(folder, home: userHome)
            if case .owned(let root) = candidate.source, !folder.hasPrefix("/") {
                // An owned worktree's servers start in the space's own folder, never from the branch's files.
                folder = URL(fileURLWithPath: root).appendingPathComponent(folder).standardizedFileURL.path
            }
            object["cwd"] = folder
        } else if case .owned(let root) = candidate.source {
            object["cwd"] = root
        }
        return .server(object)
    }

    /// The tools pi's exposure leaves the model: only `allowed` when it is given, and never one `excluded`.
    struct Tools: Equatable {
        var allowed: [String]?
        var excluded: [String] = []
    }

    /// pi's exposure as Kestrel's lists: `hidden` with `toolExposure` is Settings' "Choose which tools…" (only those, none
    /// when none is chosen), and a tool `hidden` under any other exposure is the one tool the model isn't offered.
    static func tools(_ entry: [String: Any]) -> Tools {
        let exposure = entry["exposure"] as? String
        let chosen = entry["toolExposure"] as? [String: Any] ?? [:]
        if exposure == "hidden" {
            return Tools(allowed: chosen.filter { ($0.value as? String) != "hidden" }.keys.sorted())
        }
        return Tools(allowed: nil, excluded: chosen.filter { ($0.value as? String) == "hidden" }.keys.sorted())
    }

    // MARK: Values

    /// `text` with each literal stretch in a variable of its own, so no value of the server's is on a command line:
    /// `Bearer ${X}` becomes `${SHEPHERD_MCP_SECRET__KESTREL1}${X}`.
    static func hidden(_ text: String, values: inout [String: String]) -> String {
        var out = ""
        for (literal, reference) in pieces(text) {
            if !literal.isEmpty {
                let variable = values.first { $0.value == literal }?.key ?? "\(valuePrefix)\(values.count + 1)"
                values[variable] = literal
                out += "${\(variable)}"
            }
            out += reference
        }
        return out
    }

    /// Text as literal stretches, each followed by the `${NAME}` or `${NAME:-fallback}` after it (empty at the end).
    static func pieces(_ text: String) -> [(literal: String, reference: String)] {
        var out: [(String, String)] = []
        var literal = ""
        var rest = Substring(text)
        while let open = rest.range(of: "${") {
            literal += rest[..<open.lowerBound]
            let body = rest[open.upperBound...]
            guard let close = body.firstIndex(of: "}") else { break }
            if variableName(body[..<close]) != nil {
                out.append((literal, String(rest[open.lowerBound...close])))
                literal = ""
            } else {
                literal += rest[open.lowerBound...close]
            }
            rest = body[body.index(after: close)...]
        }
        literal += rest
        if !literal.isEmpty || out.isEmpty { out.append((literal, "")) }
        return out
    }

    /// `NAME` of `NAME` or `NAME:-fallback`.
    private static func variableName(_ inside: Substring) -> Substring? {
        let name = inside.prefix { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
        guard let first = name.first, !first.isNumber else { return nil }
        let tail = inside.dropFirst(name.count)
        return tail.isEmpty || tail.hasPrefix(":-") ? name : nil
    }

    /// A project's `${SHEPHERD_…}` reads its fallback, or nothing: the app's own variables are not a repo's to read
    /// (`shepherd-mcp-project.ts`).
    static func withoutShepherdVariables(_ text: String) -> String {
        pieces(text).map { literal, reference in
            guard reference.hasPrefix("${SHEPHERD_") else { return literal + reference }
            let inside = reference.dropFirst(2).dropLast()
            guard let marker = inside.range(of: ":-") else { return literal }
            return literal + inside[marker.upperBound...]
        }.joined()
    }

    // MARK: Sources

    /// pi's name for a server's tools: `mcp__<name>`, with `-` as `_`.
    static func namespace(_ name: String) -> String { name.replacingOccurrences(of: "-", with: "_") }

    static func serversIn(_ file: URL) -> [String: Any] {
        guard let data = try? Data(contentsOf: file), let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return root[MCPConfigDocument.serversKey] as? [String: Any] ?? [:]
    }

    /// The repo's `.mcp.json`: at `cwd`, or at the nearest folder above it holding `.git`, where the search stops.
    static func repoConfig(_ cwd: String) -> URL? {
        var folder = URL(fileURLWithPath: cwd).standardizedFileURL
        let files = FileManager.default
        while true {
            let candidate = folder.appendingPathComponent(".mcp.json")
            if files.fileExists(atPath: candidate.path) { return candidate }
            if files.fileExists(atPath: folder.appendingPathComponent(".git").path) { return nil }
            let up = folder.deletingLastPathComponent()
            if up.path == folder.path { return nil }
            folder = up
        }
    }

    private static func canonical(_ path: String) -> String { PiHome.canonical(path) }

    /// The owning space's folder, when `cwd` is the exact checkout the host bound it to.
    static func owningRoot(_ owner: String, checkout: String?, cwd: String, userHome: String) -> String? {
        guard owner.hasPrefix("/"), let checkout, checkout.hasPrefix("/") else { return nil }
        let here = canonical(cwd), root = canonical(owner), home = canonical(userHome)
        guard here == canonical(checkout), here != root, here != home, root != home, root != "/" else { return nil }
        return root
    }

    static func standsIn(owner: String?, checkout: String?, cwd: String) -> String {
        guard let owner, owner.hasPrefix("/"), let checkout, checkout.hasPrefix("/"), canonical(cwd) == canonical(checkout) else { return cwd }
        return URL(fileURLWithPath: owner).standardizedFileURL.path
    }

    /// The parent holds the folder, never the other way round, and a folder is not its own parent.
    static func parentRoot(_ parent: String, standsIn here: String) -> String? {
        guard parent.hasPrefix("/") else { return nil }
        let root = URL(fileURLWithPath: parent).standardizedFileURL.path, path = URL(fileURLWithPath: here).standardizedFileURL.path
        return path != root && path.hasPrefix(root + "/") ? root : nil
    }

    static func excludedServers(_ value: String?) -> [String] {
        guard let data = value?.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        return (object["mcp"] as? [Any] ?? []).compactMap { $0 as? String }
    }

    /// What the host signs `candidate` in with: pi's name, the address pi keys its sign-in by, its `oauth` settings and the
    /// values they may read. A repo's server is registered with its address expanded and pi's default OAuth settings
    /// (`shepherd-mcp-project.ts`); only Settings' own servers may read Shepherd's variables.
    static func signIn(_ candidate: Candidate, environment: [String: String]) -> SignIn {
        let entry = candidate.entry
        var url = entry["url"] as? String ?? ""
        var oauth = entry["oauth"] as? [String: Any]
        var values: [String: String] = [:]
        switch candidate.source {
        case .settings:
            values = environment.filter { $0.key.hasPrefix(MCPPiConfig.secretPrefix) && !$0.key.hasPrefix(valuePrefix) }
        case .repo:
            url = expanded(withoutShepherdVariables(url), from: ProcessInfo.processInfo.environment)
            oauth = nil
        case .space, .owned, .parent, .extensionServer:
            if let secret = oauth?["clientSecret"] as? String { oauth?["clientSecret"] = withoutShepherdVariables(secret) }
        }
        let json = oauth.flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]) }.map { String(decoding: $0, as: UTF8.self) }
        return SignIn(name: candidate.name, url: url, oauth: json, environment: values, space: environment["SHEPHERD_MCP_SPACE"])
    }

    /// `text` with each `${NAME}` and `${NAME:-fallback}` read from `environment`; one that is not set stays as written.
    static func expanded(_ text: String, from environment: [String: String]) -> String {
        pieces(text).map { literal, reference in
            guard !reference.isEmpty else { return literal }
            let inside = reference.dropFirst(2).dropLast()
            let marker = inside.range(of: ":-")
            let name = String(marker.map { inside[..<$0.lowerBound] } ?? inside)
            if let value = environment[name], !(value.isEmpty && marker != nil) { return literal + value }
            return literal + (marker.map { String(inside[$0.upperBound...]) } ?? reference)
        }.joined()
    }

    struct LoopScope {
        var servers: Set<String>
        var writeSteps: [String]
        /// `server/tool` patterns naming the loop's write tools; none: any tool its server doesn't mark read-only.
        var writeTools: [String] = []
        func writes(_ step: String?) -> Bool { step.map(writeSteps.contains) ?? false }

        /// Kestrel's `readOnly` for a step that doesn't write: the write tools as patterns over a tool's full name, as
        /// `writePattern` reads them, and the loop extension's refusal.
        var readOnly: [String: Any] {
            let writes = writeTools.compactMap { pattern -> String? in
                guard let slash = pattern.firstIndex(of: "/") else { return nil }
                let name = "mcp__\(pattern[..<slash])__\(pattern[pattern.index(after: slash)...])"
                return String(name.unicodeScalars.map { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "*") ? Character($0) : "_" })
            }
            let where_ = writeSteps.isEmpty ? "no step" : writeSteps.joined(separator: " and ")
            return ["writes": writes,
                    "reason": "{tool} changes things outside Shepherd, and this loop runs its write tools only in \(where_) (after Pick). "
                        + "Don't post, reply or update anything in this step: say in your report what should be done."]
        }
    }

    /// A Goal loop's servers, the steps its write tools run in and which they are (`LoopScopeExtension.scope`).
    static func loopScope(_ value: String?) -> LoopScope? {
        guard let data = value?.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let servers = object["servers"] as? [Any] else { return nil }
        let writes = object["writes"] as? [String: Any]
        let steps = (writes?["steps"] as? [Any])?.compactMap { $0 as? String } ?? ["build", "reflect"]
        let tools = (writes?["tools"] as? [Any])?.compactMap { $0 as? String }.filter { $0.contains("/") } ?? []
        return LoopScope(servers: Set(servers.compactMap { $0 as? String }.map(namespace)), writeSteps: steps, writeTools: tools)
    }
}
