import Foundation
import CryptoKit
import ShepherdRemote

/// Resolve Shepherd chips locally. MSP's skill selector addresses Muse's own catalog,
/// so passing just the name could load an unrelated bundled or plugin skill.
struct MuseSkills {
    struct Entry {
        let name: String
        let url: URL
        let summary: String
        let manual: Bool
    }
    let entries: [Entry]

    init(_ roots: [URL]) {
        let files = FileManager.default
        var found = [Entry](), seen = Set<String>()
        for root in roots {
            let children = (try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
            let folders = children.contains { $0.lastPathComponent == "SKILL.md" } ? [root] : children.sorted { $0.path < $1.path }
            for folder in folders {
                let url = folder.appendingPathComponent("SKILL.md")
                guard let content = Self.read(url) else { continue }
                let fields = SkillsText.frontmatter(content)
                let name = fields.name ?? folder.lastPathComponent
                guard SkillsText.isValidName(name), seen.insert(name).inserted else { continue }
                found.append(Entry(name: name, url: url, summary: fields.description ?? "", manual: fields.disableModelInvocation))
            }
        }
        entries = found
    }

    private static func read(_ url: URL) -> String? {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, size <= 1 << 20 else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    var commands: [MuseFrame] {
        entries.map { ["name": "skill:" + $0.name, "description": $0.summary, "source": "skill"] }
    }

    var automatic: String {
        entries.filter { !$0.manual }.map { "\($0.name): \($0.summary) (\($0.url.path))" }.joined(separator: "\n")
    }

    struct Selection {
        let selector: String
        let words: String
        let transcript: String
    }

    /// The skills a message picks, written out. Nothing is written to disk.
    struct Expansion {
        var entries = [Entry]()
        var names = [String](), instructions = [String]()
        /// The message without its picks.
        var words = ""
        /// What the thread saves, and what a harness with no skill input is sent.
        var transcript = ""
    }

    func expand(_ message: String) throws -> Expansion? {
        if message.hasPrefix(OrchestratorText.reportOpening) { return nil }
        var seen = Set<String>(), picked = [Entry](), names = [String](), blocks = [String](), instructions = [String]()
        var words = "", start = message.startIndex
        for match in message.matches(of: #/```[\s\S]*?```|`[^`\n]*`|(^|\s)(\$|/skill:)(\S+)/#) {
            guard let name = match.3.map(String.init) else { continue }
            guard let entry = entries.first(where: { $0.name == name }) else {
                if match.2 == "/skill:" { throw MuseFailure("The selected skill is no longer available. Remove it or pick another skill.") }
                continue
            }
            words += message[start..<match.range.lowerBound]
            start = match.range.upperBound
            guard seen.insert(name).inserted else { continue }
            guard let text = Self.read(entry.url) else { throw MuseFailure("Could not read the selected skill.") }
            let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: CharacterSet(charactersIn: "\u{feff}"))
            var body = normalized
            if normalized.hasPrefix("---\n"), let end = normalized.range(of: "\n---\n") {
                body = String(normalized[end.upperBound...])
            }
            let location = entry.url.path.replacingOccurrences(of: "\"", with: "&quot;")
            let content = "References are relative to \(entry.url.deletingLastPathComponent().path).\n\n\(body)"
            blocks.append("<skill name=\"\(name)\" location=\"\(location)\">\n\(content)\n</skill>")
            picked.append(entry)
            names.append(name)
            instructions.append("## \(name)\n\(content)")
        }
        guard !names.isEmpty else { return nil }
        words += message[start...]
        words = words.trimmingCharacters(in: .whitespacesAndNewlines)
        if !words.isEmpty { blocks.append(words) }
        return Expansion(entries: picked, names: names, instructions: instructions, words: words, transcript: blocks.joined(separator: "\n\n"))
    }

    /// Muse also discovers user skills under CODEX_HOME/skills. Publish only the
    /// selected instructions, in this adapter's private directory, never in a project or user home.
    func selection(_ message: String, in config: URL) throws -> Selection? {
        guard let expansion = try expand(message) else { return nil }
        // MSP permits one skill part with arguments and media, never multiple skill or text parts.
        let content = expansion.instructions.joined(separator: "\n\n")
        let digest = SHA256.hash(data: Data(content.utf8))
        let selector = "shepherd-" + digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        let folder = config.appendingPathComponent("skills/\(selector)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let manifest = "---\nname: \(selector)\ndescription: Shepherd skills \(expansion.names.joined(separator: ", "))\ndisable-model-invocation: true\n---\n\(content)"
        try Data(manifest.utf8).write(to: folder.appendingPathComponent("SKILL.md"), options: .atomic)
        return Selection(selector: selector, words: expansion.words, transcript: expansion.transcript)
    }
}
