import Foundation
import ShepherdCore
import ShepherdProtocol

/// How the host starts a helper on the harness its model names: pi (`provider/id`) or Kestrel (`kestrel:provider/id`).
/// The same command lines as the pi runtime's `childLaunch` for pi, and Kestrel's child mode (`--child`) for Kestrel,
/// each from a login shell as threads are, so a helper gets the person's PATH and provider keys.
struct ChildLauncher: Sendable {
    /// Shepherd's pi: its launcher, home and the children extension a pi helper loads as its bridge.
    var pi: PiSetup?
    var bridge: String?
    /// Kestrel as this host starts it, when it is there.
    var kestrel: KestrelEngine?
    var claude: ClaudeHarness? = nil
    /// Settings ▸ Instructions, which a Kestrel helper gets as a Kestrel thread does (pi reads its own).
    var instructionsDirectory: URL = ShepherdPaths.instructionsDirectory()
    var userHome: String = NSHomeDirectory()
    /// What every helper's environment starts from (the host's, without its own Shepherd variables).
    var environment: [String: String] = ProcessInfo.processInfo.environment

    /// The parts of a helper's run its command reads.
    struct Run {
        var id: String
        var dir: URL
        var cwd: String
        var engine: AgentEngine
        /// As that harness names it: `provider/id`.
        var model: String
        var thinking: String
        var tools: [String]
        var systemPromptMode: String?
        var inheritProjectContext: Bool?
        var skills: [String]
        var extensions: [String]
        var attempt: String?
        var seed: URL?
        var ownedThread: String?
        /// The design tools a pi helper's bridge proxies to its design agent (`HostChildren.relaySpecs`), as JSON; nil for none.
        var relay: String? = nil
    }

    struct Command {
        var argv: [String]
        var environment: [String: String]
    }

    struct Unavailable: Error, CustomStringConvertible { var description: String }

    static let waitTool = "wait"

    /// The helper's own tools beside its profile's: its parent's channel, and `wait` when it can start jobs.
    static func own(_ tools: [String]) -> [String] {
        ["shepherd_parent_message"] + (tools.contains("bash") ? [waitTool] : [])
    }

    /// Where a helper's conversation is kept, as the inspector reads it.
    static func sessionFile(dir: URL, engine: AgentEngine) -> URL {
        if engine == .claude { return dir.appendingPathComponent("messages.jsonl") }
        return engine == .kestrel ? dir.appendingPathComponent("session.harness-transcript") : dir.appendingPathComponent("session.jsonl")
    }

    private func baseEnvironment(_ run: Run) -> [String: String] {
        var env = environment.filter { key, _ in
            !key.hasPrefix("SHEPHERD_") && !["PI_SESSION_ID", "PI_SESSION_FILE", "PI_PROVIDER", "PI_MODEL", "PI_REASONING_LEVEL"].contains(key)
        }
        if let owned = run.ownedThread, let attempt = run.attempt {
            env["SHEPHERD_OWNED_THREAD"] = owned
            env["SHEPHERD_OWNED_BASH"] = attempt
        }
        env["SHEPHERD_CHILD"] = "1"
        return env
    }

    func command(_ run: Run) throws -> Command {
        switch run.engine {
        case .claude:
            guard let claude else { throw Unavailable(description: "Install and enable Claude Code to use it for helpers.") }
            return try claude.helper(run, instructions: instructionsDirectory, userHome: userHome)
        case .kestrel: return try kestrelCommand(run)
        case .pi: return try piCommand(run)
        default: throw Unavailable(description: "Helpers run on Pi, Kestrel or Claude Code; \(run.engine.rawValue) isn't one this Shepherd starts helpers on.")
        }
    }

    private func piCommand(_ run: Run) throws -> Command {
        guard let pi, let bridge else { throw Unavailable(description: "Shepherd child extension path is missing") }
        var env = baseEnvironment(run)
        env["PI_OFFLINE"] = "1"
        let own = Self.own(run.tools)
        if own.contains(Self.waitTool) { env["SHEPHERD_CHILD_WAIT"] = "1" }
        env["SHEPHERD_CHILD_TOOLS"] = String(decoding: try JSONSerialization.data(withJSONObject: run.tools + own), as: UTF8.self)
        if let relay = run.relay { env["SHEPHERD_CHILD_RELAY"] = relay }
        let trusted = PiHome.canonical(run.cwd) != PiHome.canonical(userHome)
        var words = ["--mode", "rpc", "--no-extensions", "--no-skills", "--no-prompt-templates", "--no-themes", trusted ? "--approve" : "--no-approve",
                     "-e", bridge, "--session", Self.sessionFile(dir: run.dir, engine: .pi).path, "--model", run.model, "--thinking", run.thinking,
                     "--tools", (run.tools + own).joined(separator: ","),
                     run.systemPromptMode == "replace" ? "--system-prompt" : "--append-system-prompt", run.dir.appendingPathComponent("prompt.md").path]
        if run.inheritProjectContext == false { words.append("--no-context-files") }
        for skill in run.skills { words += ["--skill", skill] }
        var loaded: Set<String> = [PiHome.canonical(bridge)]
        for file in run.extensions where loaded.insert(PiHome.canonical(file)).inserted { words += ["-e", file] }
        let script = "cd -- \(PiLaunch.quoted(run.cwd)) && exec \(PiLaunch.quoted(pi.launcher.path))" + words.map { " " + PiLaunch.quoted($0) }.joined()
        return Command(argv: PiLaunch.Line(script: script).argv, environment: env)
    }

    private func kestrelCommand(_ run: Run) throws -> Command {
        guard let kestrel else { throw Unavailable(description: "Kestrel isn't on this Shepherd, so a kestrel: model can't run a helper here.") }
        let model: KestrelLaunch.Model
        do { model = try KestrelLaunch.model(run.model, endpointProviders: kestrel.endpointProviders) }
        catch { throw Unavailable(description: String(describing: error)) }
        var env = baseEnvironment(run).merging(kestrel.environment) { $1 }
        env.removeValue(forKey: KestrelLaunch.hostToolsKey)
        // A helper's instructions: its profile's prompt, then the files a Kestrel thread reads, unless the profile says not to.
        var prompt = (try? String(contentsOf: run.dir.appendingPathComponent("prompt.md"), encoding: .utf8)) ?? ""
        if run.inheritProjectContext != false {
            let context = KestrelLaunch.instructions(cwd: run.cwd, instructionsDirectory: instructionsDirectory, userHome: userHome)
            if !context.isEmpty { prompt += "\n\n" + context }
        }
        let promptFile = run.dir.appendingPathComponent("kestrel-prompt.md")
        try PiHome.write(Data(prompt.utf8), to: promptFile, mode: 0o600)
        var skillsFolder: URL?
        if !run.skills.isEmpty {
            // Kestrel reads folders of skills: one holding just the helper's.
            let folder = run.dir.appendingPathComponent("skills", isDirectory: true)
            try? FileManager.default.removeItem(at: folder)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            for skill in run.skills {
                let source = URL(fileURLWithPath: skill)
                let directory = source.lastPathComponent == "SKILL.md" ? source.deletingLastPathComponent() : source
                try? FileManager.default.createSymbolicLink(at: folder.appendingPathComponent(directory.lastPathComponent), withDestinationURL: directory)
            }
            skillsFolder = folder
        }
        var words = kestrel.command + ["--provider", model.provider, "--provider-label", model.label, "--model", model.id,
                                       "--session-dir", run.dir.path, "--session-id", "session", "--cwd", run.cwd, "--max-turns", "100000",
                                       "--child", "--tools", (run.tools + Self.own(run.tools)).joined(separator: ","),
                                       run.systemPromptMode == "replace" ? "--system-prompt-file" : "--append-system-prompt-file", promptFile.path]
        if run.thinking != "off" { words += ["--thinking", run.thinking] }
        if let seed = run.seed { words += ["--seed-messages", seed.path] }
        if let skillsFolder { words += ["--skills", skillsFolder.path] }
        let script = "cd -- \(PiLaunch.quoted(run.cwd)) && exec" + words.map { " " + PiLaunch.quoted($0) }.joined()
        return Command(argv: PiLaunch.Line(script: script).argv, environment: env)
    }
}

/// A helper that starts from its parent's conversation (`context: "fork"`): the parent's messages through its last complete
/// tool batch, in the form the helper's harness reads: a pi session file, or Kestrel's seed (wire messages, one a line).
enum ChildFork {
    /// The parent's model context as wire messages: what follows its last compaction, led by that summary.
    static func context(_ messages: [[String: Any]]) -> [[String: Any]] {
        guard let last = messages.lastIndex(where: { $0["role"] as? String == "compactionSummary" }) else { return messages }
        return Array(messages[last...])
    }

    /// Cut before the first call without its result, as the pi runtime's fork omits in-flight calls; returns the kept
    /// messages and how many were left out.
    static func complete(_ messages: [[String: Any]]) -> (kept: [[String: Any]], omitted: Int) {
        var open: [String: Int] = [:]
        for (index, message) in messages.enumerated() {
            switch message["role"] as? String {
            case "assistant":
                for block in message["content"] as? [[String: Any]] ?? [] where block["type"] as? String == "toolCall" {
                    if let id = block["id"] as? String { open[id] = index }
                }
            case "toolResult":
                if let id = message["toolCallId"] as? String { open[id] = nil }
            default: break
            }
        }
        let cut = open.values.min() ?? messages.count
        return (Array(messages[..<cut]), messages.count - cut)
    }

    /// A Kestrel transcript file's messages (`<session>.harness-transcript`).
    static func transcript(_ file: URL) -> [[String: Any]] {
        guard let data = FileManager.default.contents(atPath: file.path) else { return [] }
        return data.split(separator: 10).compactMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
    }

    /// Kestrel's seed: one message a line.
    static func writeSeed(_ messages: [[String: Any]], to file: URL) throws {
        var data = Data()
        for message in messages where JSONSerialization.isValidJSONObject(message) {
            data += try JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes]) + Data([10])
        }
        try PiHome.write(data, to: file, mode: 0o600)
    }

    /// A pi session file: its header, then each message as an entry on one branch. Notes (`custom`) stay notes; a compaction's
    /// summary is a note the model reads.
    static func writePiSession(_ messages: [[String: Any]], cwd: String, parentSession: String?, to file: URL) throws {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let now = formatter.string(from: Date())
        var header: [String: Any] = ["type": "session", "version": 3, "id": UUID().uuidString.lowercased(), "timestamp": now, "cwd": PiHome.canonical(cwd)]
        if let parentSession { header["parentSession"] = parentSession }
        var lines: [[String: Any]] = [header]
        var parent: String?
        for message in messages {
            let id = String(UUID().uuidString.lowercased().prefix(8))
            var entry: [String: Any] = ["id": id, "parentId": parent ?? NSNull(), "timestamp": now]
            switch message["role"] as? String {
            case "custom":
                entry["type"] = "custom_message"
                entry["customType"] = message["customType"] as? String ?? "note"
                entry["content"] = message["content"] ?? ""
                entry["display"] = message["display"] as? Bool ?? false
            case "compactionSummary":
                entry["type"] = "custom_message"
                entry["customType"] = "shepherd-fork-summary"
                entry["content"] = "The conversation so far, summarized:\n\n" + (message["summary"] as? String ?? "")
                entry["display"] = false
            case "user", "assistant", "toolResult":
                entry["type"] = "message"
                entry["message"] = message
            default:
                continue
            }
            lines.append(entry)
            parent = id
        }
        var data = Data()
        for line in lines where JSONSerialization.isValidJSONObject(line) {
            data += try JSONSerialization.data(withJSONObject: line, options: [.withoutEscapingSlashes]) + Data([10])
        }
        try PiHome.write(data, to: file, mode: 0o600)
    }

    /// A pi session file's messages on its current branch, in wire form (custom notes as `custom`): a pi parent's context.
    static func piSessionMessages(_ file: URL) -> [[String: Any]] {
        guard let data = FileManager.default.contents(atPath: file.path) else { return [] }
        var entries: [String: [String: Any]] = [:], order: [String] = []
        for line in data.split(separator: 10) {
            guard let entry = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], entry["type"] as? String != "session",
                  let id = entry["id"] as? String else { continue }
            entries[id] = entry
            order.append(id)
        }
        var branch: [String] = [], cursor = order.last, seen = Set<String>()
        while let id = cursor, let entry = entries[id], seen.insert(id).inserted {
            branch.append(id)
            cursor = entry["parentId"] as? String
        }
        return branch.reversed().compactMap { id -> [String: Any]? in
            guard let entry = entries[id] else { return nil }
            switch entry["type"] as? String {
            case "message": return entry["message"] as? [String: Any]
            case "custom_message": return ["role": "custom", "customType": entry["customType"] ?? "note", "content": entry["content"] ?? "", "display": entry["display"] ?? false]
            case "compaction": return ["role": "compactionSummary", "summary": entry["summary"] ?? ""]
            default: return nil
            }
        }
    }
}
