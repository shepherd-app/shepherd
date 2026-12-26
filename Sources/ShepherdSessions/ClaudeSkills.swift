import Foundation
import ShepherdRemote

/// Only the directories selected by the host. Claude's personal skills, plugins and
/// shell substitutions stay disabled, even for an explicitly attached skill.
struct ClaudeSkills {
    struct Unavailable: Error {}
    struct Entry {
        let name: String
        let url: URL
        let description: String
        let manual: Bool
    }
    private var entries: [Entry] = []

    init(_ roots: [URL]) {
        var seen = Set<String>()
        for root in roots {
            let files = FileManager.default
            let folders = files.fileExists(atPath: root.appendingPathComponent("SKILL.md").path) ? [root] :
                (try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
            for folder in folders.sorted(by: { $0.path < $1.path }) {
                let url = folder.appendingPathComponent("SKILL.md")
                guard let text = Self.read(url) else { continue }
                let fields = SkillsText.frontmatter(text)
                let name = fields.name ?? folder.lastPathComponent
                guard SkillsText.isValidName(name), seen.insert(name).inserted else { continue }
                entries.append(Entry(name: name, url: url, description: fields.description ?? "", manual: fields.disableModelInvocation))
            }
        }
    }

    private static func read(_ url: URL) -> String? {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, size <= 1 << 20 else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    var commands: [[String: String]] {
        entries.map { ["name": "skill:" + $0.name, "description": $0.description, "source": "skill"] }
    }

    var automatic: String {
        let list = entries.filter { !$0.manual && !$0.description.isEmpty }.map { "- \($0.name): \($0.description)\n  \($0.url.path)" }
        return list.isEmpty ? "" : "Read the matching Shepherd skill before working on its task:\n" + list.joined(separator: "\n")
    }

    /// Shepherd's native transcript parser expects the named block first. The CLI gets
    /// the same resolved instructions as user content, not an unknown slash command.
    func expanded(_ message: String) throws -> String {
        if message.hasPrefix(OrchestratorText.reportOpening) { return message }
        var seen = Set<String>(), blocks = [String](), words = "", start = message.startIndex
        for token in message.matches(of: #/```[\s\S]*?```|`[^`\n]*`|(^|\s)(\$|/skill:)(\S+)/#) {
            guard let name = token.3.map(String.init) else { continue }
            guard let entry = entries.first(where: { $0.name == name }) else {
                if token.2 == "/skill:" { throw Unavailable() }
                continue
            }
            words += message[start..<token.range.lowerBound]
            start = token.range.upperBound
            guard seen.insert(name).inserted else { continue }
            guard let text = Self.read(entry.url) else { throw Unavailable() }
            var body = text.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: CharacterSet(charactersIn: "\u{feff}"))
            if body.hasPrefix("---\n"), let end = body.range(of: "\n---\n") { body = String(body[end.upperBound...]) }
            guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Unavailable() }
            let path = entry.url.path.replacingOccurrences(of: "\"", with: "&quot;")
            blocks.append("<skill name=\"\(name)\" location=\"\(path)\">\nReferences are relative to \(entry.url.deletingLastPathComponent().path).\n\n\(body)\n</skill>")
        }
        guard !blocks.isEmpty else { return message }
        words += message[start...]
        words = words.trimmingCharacters(in: .whitespacesAndNewlines)
        if !words.isEmpty { blocks.append(words) }
        return blocks.joined(separator: "\n\n")
    }
}
