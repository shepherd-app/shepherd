import Darwin
import Foundation

/// Shepherd's subagent profiles as the host's child runtime reads them (`HostChildren`): the same files, rules and
/// messages as the pi runtime's parser (`Extensions/shepherd-children-config.ts`), so a profile means the same helper
/// whichever harness its parent runs on. `ChildProfilesTests` pins the two against each other.
enum ChildProfiles {
    struct Bundled {
        var description: String
        var tools: [String]
        var prompt: String
    }

    static let bundled: [(name: String, Bundled)] = [
        ("scout", Bundled(description: "Find relevant code and facts. Do not edit files.", tools: ["read", "grep", "find", "ls"],
                          prompt: "Find relevant code and facts. Return concise findings with file paths. Do not edit files.")),
        ("reviewer", Bundled(description: "Review for correctness and security. Do not edit files.", tools: ["read", "grep", "find", "ls"],
                             prompt: "Review for correctness and security. Report actionable findings with paths and evidence. Do not edit files.")),
        ("planner", Bundled(description: "Reads the code and proposes a bounded plan before anyone starts editing.", tools: ["read", "grep", "find", "ls"],
                            prompt: "Inspect the code and propose a bounded implementation plan. Do not edit files.")),
        ("worker", Bundled(description: "Implement only the assigned task and run focused checks.", tools: ["read", "grep", "find", "ls", "bash", "edit", "write"],
                           prompt: "Implement only the assigned task. Inspect local conventions, preserve unrelated work, and run focused checks. Never commit or push.")),
    ]
    static let roleNames = bundled.map(\.name)
    static let workerTools = bundled.first { $0.name == "worker" }!.1.tools
    static let thinkingLevels = ["off", "minimal", "low", "medium", "high", "xhigh", "max"]
    static let piBuiltinTools = ["read", "bash", "edit", "write", "grep", "find", "ls"]
    static let readLevelBuiltins = ["grep", "find", "ls"]
    static let designRelayedTools = [
        "design_read", "design_check", "system_read", "comment_list", "board_write", "board_edit", "boards_edit", "board_search",
        "board_render", "board_interact", "design_export", "board_extract", "checkpoint_create", "checkpoint_list", "canvas_update", "system_write",
    ]
    static let designTools = designRelayedTools + ["comment_reply", "markup_propose", "checkpoint_restore"]
    static let seedMarker = ".shepherd-defaults-v1"
    static let supported: Set<String> = ["package", "name", "description", "model", "thinking", "tools", "prompt", "systemPrompt", "systemPromptMode",
                                         "inheritProjectContext", "inheritSkills", "defaultContext", "context", "skills", "skill", "skillPath",
                                         "extensions", "subagentOnlyExtensions", "aliases", "alias", "disabled"]

    /// Whether a parent whose tools are `active` lets a child have `name`.
    static func parentAllows(_ name: String, _ active: [String]) -> Bool {
        active.contains(name) || (readLevelBuiltins.contains(name) && active.contains("read"))
    }

    /// The files Shepherd writes into an empty profile folder.
    static var defaultFiles: [String: String] {
        Dictionary(uniqueKeysWithValues: bundled.map { name, role in
            (name + ".md", "---\nname: \(name)\ndescription: \(jsonString(role.description))\ntools: [\(role.tools.joined(separator: ", "))]\n"
                + "systemPromptMode: append\ninheritProjectContext: true\n---\n\n\(role.prompt)\n")
        })
    }

    private static func jsonString(_ text: String) -> String {
        String(decoding: (try? JSONSerialization.data(withJSONObject: [text], options: [.withoutEscapingSlashes])) ?? Data("[\"\"]".utf8), as: UTF8.self)
            .dropFirst().dropLast().description
    }

    // MARK: - Defaults

    struct Defaults: Equatable {
        var concurrency = 4
        var thinking: String?
        var context = "fresh"
        var model: String?

        var json: [String: Any] {
            var value: [String: Any] = ["concurrency": concurrency, "context": context, "scope": "shepherd"]
            if let thinking { value["thinking"] = thinking }
            if let model { value["model"] = model }
            return value
        }
    }

    struct Problem: Error, CustomStringConvertible {
        var description: String
        init(_ description: String) { self.description = description }
    }

    /// Settings ▸ Agents ▸ Subagents' defaults, from a launch's environment (`AppSettings.childEnvironment`).
    static func defaults(_ env: [String: String]) throws -> Defaults {
        let concurrency = env["SHEPHERD_CHILD_CONCURRENCY"].map { Int($0) ?? -1 } ?? 4
        let thinking = env["SHEPHERD_CHILD_THINKING"].flatMap { $0.isEmpty ? nil : $0 }
        let context = env["SHEPHERD_CHILD_CONTEXT"].flatMap { $0.isEmpty ? nil : $0 } ?? "fresh"
        guard (1...16).contains(concurrency) else { throw Problem("Child concurrency must be 1..16") }
        if let thinking, !thinkingLevels.contains(thinking) { throw Problem("Invalid child thinking default") }
        guard ["fresh", "fork"].contains(context) else { throw Problem("Invalid child context default") }
        return Defaults(concurrency: concurrency, thinking: thinking, context: context,
                        model: env["SHEPHERD_CHILD_MODEL"].flatMap { $0.isEmpty ? nil : $0 })
    }

    // MARK: - A profile

    struct Profile {
        var name: String
        var description: String?
        var source: String
        var filePath: String?
        var prompt: String?
        var model: String?
        var thinking: String?
        var context: String?
        var systemPromptMode: String?
        var inheritProjectContext: Bool?
        var inheritSkills = false
        var tools: [String]?
        var skills: [String] = []
        var skillPaths: [String] = []
        var extensions: [String] = []
        var aliases: [String] = []
        var disabled = false
        var error: String?
        var unavailableTools: [String]?

        var json: [String: Any] {
            var value: [String: Any] = ["name": name, "source": source]
            func put(_ key: String, _ item: Any?) { if let item { value[key] = item } }
            put("description", description); put("filePath", filePath); put("prompt", prompt); put("model", model)
            put("thinking", thinking); put("context", context); put("systemPromptMode", systemPromptMode)
            put("inheritProjectContext", inheritProjectContext); put("tools", tools); put("error", error)
            put("unavailableTools", unavailableTools)
            if error == nil {
                value["inheritSkills"] = inheritSkills; value["skills"] = skills; value["skillPaths"] = skillPaths
                value["extensions"] = extensions; value["aliases"] = aliases; value["disabled"] = disabled
            }
            return value
        }
    }

    /// One profile file, or why it can't run. `file` is its path, for relative paths and messages.
    static func parse(_ text: String, file: String) throws -> Profile {
        let (fields, body) = try Frontmatter.split(text)
        let unknown = Frontmatter.order(fields.keys.filter { !supported.contains($0) }, in: text)
        if !unknown.isEmpty { throw Problem("Unsupported agent fields: \(unknown.joined(separator: ", "))") }
        guard case .string(let rawName)? = fields["name"], !rawName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              case .string(let description)? = fields["description"], !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Problem("An agent needs a name and description")
        }
        var package: String?
        if let value = fields["package"] {
            guard case .string(let text) = value, text.wholeMatch(of: #/[a-zA-Z0-9][a-zA-Z0-9_-]*/#) != nil else { throw Problem("Invalid agent package") }
            package = text
        }
        let name = package.map { "\($0).\(rawName)" } ?? rawName
        if name.count > 80 || description.count > 16384 { throw Problem("Agent name or description is too long") }
        for field in ["inheritProjectContext", "inheritSkills", "disabled"] {
            if let value = fields[field], value.bool == nil { throw Problem("Invalid \(field)") }
        }
        let thinking: String? = fields["thinking"].map { $0.bool == false ? "off" : $0.string ?? "\u{0}" }
        if let thinking, !thinkingLevels.contains(thinking) { throw Problem("Invalid thinking") }
        let contextValue = fields["defaultContext"] ?? fields["context"]
        let context = contextValue.map { $0.string ?? "\u{0}" }
        if let context, !["fresh", "fork"].contains(context) { throw Problem("Invalid defaultContext") }
        let modeValue = fields["systemPromptMode"].map { $0.string ?? "\u{0}" } ?? (name == "delegate" ? "append" : "replace")
        guard ["append", "replace"].contains(modeValue) else { throw Problem("Invalid systemPromptMode") }
        let promptValue = fields["prompt"] ?? fields["systemPrompt"] ?? .string(body)
        var model: String?
        if let value = fields["model"] {
            guard case .string(let text) = value else { throw Problem("Invalid or empty prompt/model") }
            model = text
        }
        guard case .string(let prompt) = promptValue, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, prompt.count <= 65536 else {
            throw Problem("Invalid or empty prompt/model")
        }
        if fields["tools"]?.string == "inherit" {
            throw Problem("tools: inherit is unsupported. Omit tools for Pi builtins or list tools and explicit extension files.")
        }
        let tools = try fields["tools"].map { try list($0, "tools") }
        let base = URL(fileURLWithPath: file).deletingLastPathComponent()
        let extensions = try (try list(fields["extensions"], "extensions") + list(fields["subagentOnlyExtensions"], "subagentOnlyExtensions"))
            .map { try resolve($0, base: base) }
        for path in extensions {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue else {
                throw Problem("Extensions must name explicit local files, not packages or directories")
            }
        }
        var profile = Profile(name: name, description: description, source: "shepherd", filePath: file, prompt: prompt, model: model,
                              thinking: thinking, context: context, systemPromptMode: modeValue,
                              inheritProjectContext: fields["inheritProjectContext"]?.bool ?? (name == "delegate"),
                              inheritSkills: fields["inheritSkills"]?.bool ?? false, tools: tools,
                              skills: try list(fields["skills"] ?? fields["skill"], "skills"),
                              skillPaths: try list(fields["skillPath"], "skillPath").map { try resolve($0, base: base) },
                              extensions: extensions, aliases: try list(fields["aliases"] ?? fields["alias"], "aliases"),
                              disabled: fields["disabled"]?.bool == true)
        let unavailable = unavailableTools(profile)
        if !unavailable.isEmpty { profile.unavailableTools = unavailable }
        return profile
    }

    /// Tools a profile lists that no child can provide: not a harness's own, not relayed, and no extension to supply them.
    static func unavailableTools(_ profile: Profile) -> [String] {
        guard let tools = profile.tools, profile.extensions.isEmpty else { return [] }
        return tools.filter { !piBuiltinTools.contains($0) && $0 != "shepherd_parent_message" && !designTools.contains($0) }
    }

    private static func list(_ value: Frontmatter.Value?, _ field: String) throws -> [String] {
        switch value {
        case nil, .null, .bool(false): return []
        case .string(let text): return text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        case .list(let items):
            let texts = items.compactMap(\.string)
            guard texts.count == items.count, texts.allSatisfy({ !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else {
                throw Problem("\(field) must be a string list")
            }
            return texts
        default: throw Problem("\(field) must be a string list")
        }
    }

    private static func resolve(_ path: String, base: URL) throws -> String {
        let expanded = path.hasPrefix("~/") ? NSHomeDirectory() + "/" + path.dropFirst(2) : path
        let url = expanded.hasPrefix("/") ? URL(fileURLWithPath: expanded) : base.appendingPathComponent(expanded)
        guard let real = realpath(url.path, nil) else { throw Problem("ENOENT: no such file or directory, lstat '\(url.path)'") }
        defer { free(real) }
        return String(cString: real)
    }

    /// A file that doesn't parse: its name as best it reads, and the reason.
    static func failed(_ text: String, file: String, error: Error) -> Profile {
        var name = URL(fileURLWithPath: file).deletingPathExtension().lastPathComponent
        if let (fields, _) = try? Frontmatter.split(text), case .string(let raw)? = fields["name"],
           !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, raw.count <= 80 {
            name = fields["package"]?.string.map { "\($0).\(raw)" } ?? raw
        }
        return Profile(name: name, source: "shepherd", filePath: file, error: String(describing: error))
    }

    // MARK: - Discovery

    struct Catalog {
        var agents: [Profile]
        var diagnostics: [[String: Any]]
    }

    /// Seeds Shepherd's folder with the default profiles once, as the pi runtime does.
    static func ensure(_ directory: URL) throws {
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw Problem("The subagent folder cannot be a symbolic link") }
        let marker = directory.appendingPathComponent(seedMarker)
        guard !files.fileExists(atPath: marker.path) else { return }
        for (file, text) in defaultFiles {
            let fd = open(directory.appendingPathComponent(file).path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { continue }
            _ = text.withCString { write(fd, $0, strlen($0)) }
            Darwin.close(fd)
        }
        let fd = open(marker.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        if fd >= 0 { _ = write(fd, "1\n", 2); Darwin.close(fd) }
    }

    /// A space's own profiles (`.shepherd/agents`) load beside Shepherd's and win over one of the same name; the home folder
    /// is no space.
    static func projectFolders(cwd: String?, userHome: String = NSHomeDirectory()) -> [URL] {
        guard let cwd, let real = realpath(cwd, nil) else { return [] }
        defer { free(real) }
        let path = String(cString: real)
        guard path != PiHome.canonical(userHome) else { return [] }
        let folder = URL(fileURLWithPath: path).appendingPathComponent(".shepherd/agents", isDirectory: true)
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory) && isDirectory.boolValue ? [folder] : []
    }

    static func discover(shared: URL, cwd: String?, userHome: String = NSHomeDirectory()) -> Catalog {
        do { try ensure(shared) } catch { return Catalog(agents: [], diagnostics: [["source": "shepherd", "error": String(describing: error)]]) }
        let owned: (agents: [Profile], diagnostics: [[String: Any]])
        do { owned = try scan(shared, source: "shepherd") }
        catch { return Catalog(agents: [], diagnostics: [["source": "shepherd", "error": String(describing: error)]]) }
        var agents: [Profile] = [], diagnostics: [[String: Any]] = [], taken = Set<String>()
        for folder in projectFolders(cwd: cwd, userHome: userHome) {
            let found: (agents: [Profile], diagnostics: [[String: Any]])
            do { found = try scan(folder, source: "project") }
            catch { diagnostics.append(["source": "project", "filePath": folder.path, "error": String(describing: error)]); continue }
            diagnostics += found.diagnostics
            var names = Set<String>()
            for agent in found.agents where !taken.contains(agent.name) { agents.append(agent); names.insert(agent.name) }
            taken.formUnion(names)
        }
        agents += owned.agents.filter { !taken.contains($0.name) }
        diagnostics += owned.diagnostics.filter { !taken.contains($0["name"] as? String ?? "") }
        return Catalog(agents: agents, diagnostics: diagnostics)
    }

    private static func scan(_ root: URL, source: String) throws -> (agents: [Profile], diagnostics: [[String: Any]]) {
        var agents: [Profile] = [], diagnostics: [[String: Any]] = [], folders = 0
        guard let canonical = realpath(root.path, nil) else { throw Problem("The subagent folder is missing") }
        let rootPath = String(cString: canonical)
        free(canonical)
        func scan(_ directory: URL, depth: Int) throws {
            var info = stat()
            guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT != S_IFLNK else { throw Problem("Subagent folders cannot follow symbolic links") }
            folders += 1
            if folders > 512 { throw Problem("At most 512 subagent folders can be scanned") }
            if depth > 16 { throw Problem("Subagent folders can nest at most 16 levels") }
            let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
            for name in names where !name.hasPrefix(".") && !["node_modules", "skills"].contains(name) {
                let file = directory.appendingPathComponent(name)
                var entry = stat()
                guard lstat(file.path, &entry) == 0 else { continue }
                if entry.st_mode & S_IFMT == S_IFDIR { try scan(file, depth: depth + 1); continue }
                guard name.hasSuffix(".md"), !name.hasSuffix(".chain.md") else { continue }
                if agents.count >= 512 { throw Problem("At most 512 subagent files can load") }
                var text = ""
                do {
                    guard entry.st_mode & S_IFMT == S_IFREG, entry.st_size <= 128 * 1024 else { throw Problem("Choose a regular UTF-8 agent file of at most 128 KiB") }
                    guard let data = FileManager.default.contents(atPath: file.path), let decoded = String(data: data, encoding: .utf8) else {
                        throw Problem("The encoded data was not valid for encoding utf-8")
                    }
                    text = decoded
                    var agent = try parse(text, file: file.path)
                    agent.source = source
                    agents.append(agent)
                } catch {
                    var failed = failed(text, file: file.path, error: error)
                    failed.source = source
                    agents.append(failed)
                    diagnostics.append(failed.json)
                }
            }
        }
        _ = rootPath
        try scan(root, depth: 0)
        var counts: [String: Int] = [:]
        for agent in agents { counts[agent.name, default: 0] += 1 }
        for index in agents.indices where counts[agents[index].name, default: 0] > 1 {
            agents[index].error = "Duplicate subagent name: \(agents[index].name)"
            var row: [String: Any] = ["name": agents[index].name, "source": agents[index].source, "error": agents[index].error!]
            row["filePath"] = agents[index].filePath
            diagnostics.append(row)
        }
        return (agents, diagnostics)
    }

    /// The profiles a name could be a misspelling or a longer form of; a start with one is refused, never run as another.
    static func close(_ name: String, among agents: [Profile]) -> [String] {
        func tokens(_ text: String) -> Set<String> {
            Set(text.lowercased().split(whereSeparator: { !($0.isLetter && $0.isASCII) && !$0.isNumber }).map(String.init))
        }
        func distance(_ a: [Character], _ b: [Character]) -> Int {
            var row = Array(0...b.count)
            for i in 1...max(a.count, 1) where a.count > 0 {
                var next = [i]
                for j in 1...max(b.count, 1) where b.count > 0 {
                    next.append(min(row[j] + 1, next[j - 1] + 1, row[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1)))
                }
                if b.isEmpty { next = [i] }
                row = next
            }
            return a.isEmpty ? b.count : row[b.count]
        }
        let wanted = tokens(name), lower = Array(name.lowercased())
        return Array(agents.map(\.name).filter { other in
            let theirs = tokens(other)
            return wanted.isSubset(of: theirs) || theirs.isSubset(of: wanted)
                || distance(lower, Array(other.lowercased())) <= (other.count > 4 ? 2 : 1)
        }.prefix(3))
    }

    static func unknownAgentMessage(_ name: String, agents: [Profile], matches: [Profile] = []) -> String {
        if matches.count > 1 {
            return "Ambiguous agent \"\(name)\". It names \(matches.map { "\($0.name) (\($0.source)\($0.filePath.map { ", \($0)" } ?? ""))" }.joined(separator: " and ")). Pass agent as one profile's full name."
        }
        let roles = roleNames.filter { role in agents.contains { $0.name == role } }
        let profiles = agents.filter { !roleNames.contains($0.name) }.map(\.name)
        let near = close(name, among: agents)
        return "Unknown agent \"\(name)\". "
            + (near.isEmpty ? "agent picks a profile; a label goes in name. "
               : "Did you mean \(near.joined(separator: " or "))? Pass agent: \"\(near[0])\"\(near.count == 1 ? "" : " (or another)"), and name: \"\(name)\" if it is only a label. ")
            + "Roles: \(roles.isEmpty ? "none (the default files were removed)" : roles.joined(separator: ", ")). "
            + "Profiles: \(profiles.isEmpty ? "none discovered" : profiles.joined(separator: ", ")). shepherd_child_agents lists each with its source."
    }
}

/// The YAML a profile's frontmatter uses: `key: value` pairs whose values are strings (plain, quoted, `|` or `>` blocks),
/// booleans, `null`, and lists (`[a, b]` or `- item` lines).
enum Frontmatter {
    indirect enum Value: Equatable {
        case string(String), bool(Bool), null, list([Value])

        var string: String? { if case .string(let text) = self { text } else { nil } }
        var bool: Bool? { if case .bool(let value) = self { value } else { nil } }
    }

    /// The fields and the body after the closing `---`. A file without frontmatter has none.
    static func split(_ text: String) throws -> ([String: Value], String) {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        guard normalized.hasPrefix("---\n") || normalized == "---" else {
            throw ChildProfiles.Problem("Agent frontmatter must be an object")
        }
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let end = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) else {
            throw ChildProfiles.Problem("Agent frontmatter must be an object")
        }
        let body = lines[(end + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let fields = try parse(Array(lines[1..<end]))
        guard !fields.isEmpty else { throw ChildProfiles.Problem("Agent frontmatter must be an object") }
        return (fields, body)
    }

    /// `keys` in the order the text names them.
    static func order(_ keys: [String], in text: String) -> [String] {
        keys.sorted { (text.range(of: "\n" + $0 + ":")?.lowerBound ?? text.endIndex) < (text.range(of: "\n" + $1 + ":")?.lowerBound ?? text.endIndex) }
    }

    private static func parse(_ lines: [String]) throws -> [String: Value] {
        var fields: [String: Value] = [:]
        var index = 0
        while index < lines.count {
            let line = lines[index]
            index += 1
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            guard !line.hasPrefix(" "), !line.hasPrefix("\t"), let colon = line.firstIndex(of: ":") else {
                throw ChildProfiles.Problem("Agent frontmatter must be an object")
            }
            let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            let rest = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if rest.isEmpty {
                // A block list, or nothing.
                var items: [Value] = []
                while index < lines.count, lines[index].trimmingCharacters(in: .whitespaces).hasPrefix("- ") || lines[index].trimmingCharacters(in: .whitespaces) == "-" {
                    let item = lines[index].trimmingCharacters(in: .whitespaces).dropFirst(1).trimmingCharacters(in: .whitespaces)
                    items.append(scalar(item))
                    index += 1
                }
                fields[key] = items.isEmpty ? .null : .list(items)
            } else if rest == "|" || rest == ">" || rest == "|-" || rest == ">-" {
                var block: [String] = []
                var indent: Int?
                while index < lines.count {
                    let next = lines[index]
                    if next.trimmingCharacters(in: .whitespaces).isEmpty { block.append(""); index += 1; continue }
                    let lead = next.prefix { $0 == " " }.count
                    if lead == 0 { break }
                    indent = indent ?? lead
                    block.append(String(next.dropFirst(min(lead, indent!))))
                    index += 1
                }
                while block.last == "" { block.removeLast() }
                let joined = rest.hasPrefix("|") ? block.joined(separator: "\n") : block.joined(separator: " ")
                fields[key] = .string(rest.hasSuffix("-") ? joined : joined + "\n")
            } else {
                fields[key] = rest.hasPrefix("[") ? try flowList(rest) : scalar(rest)
            }
        }
        return fields
    }

    private static func flowList(_ text: String) throws -> Value {
        guard text.hasSuffix("]") else { throw ChildProfiles.Problem("Agent frontmatter must be an object") }
        let inner = text.dropFirst().dropLast()
        var items: [Value] = [], current = "", quote: Character?
        for character in inner {
            if let open = quote {
                current.append(character)
                if character == open { quote = nil }
            } else if character == "\"" || character == "'" {
                quote = character; current.append(character)
            } else if character == "," {
                items.append(scalar(current.trimmingCharacters(in: .whitespaces))); current = ""
            } else { current.append(character) }
        }
        let last = current.trimmingCharacters(in: .whitespaces)
        if !last.isEmpty || !items.isEmpty { items.append(scalar(last)) }
        return .list(items)
    }

    private static func scalar(_ text: String) -> Value {
        if text.hasPrefix("\""), text.hasSuffix("\""), text.count >= 2,
           let decoded = try? JSONSerialization.jsonObject(with: Data("[\(text)]".utf8)) as? [String], let value = decoded.first {
            return .string(value)
        }
        if text.hasPrefix("'"), text.hasSuffix("'"), text.count >= 2 {
            return .string(String(text.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'"))
        }
        // A comment after a plain value.
        var plain = text
        if let hash = plain.range(of: " #") { plain = String(plain[..<hash.lowerBound]).trimmingCharacters(in: .whitespaces) }
        switch plain {
        case "true", "True", "TRUE": return .bool(true)
        case "false", "False", "FALSE": return .bool(false)
        case "null", "~", "": return .null
        default: return .string(plain)
        }
    }
}
