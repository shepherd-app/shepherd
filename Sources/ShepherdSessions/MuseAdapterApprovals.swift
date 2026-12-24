import Foundation

/// What a Muse Code approval card says, in the words a Codex approval uses: the command and its folder, the file, or the
/// tool and its server. Whatever those words don't cover is listed under them by name, so nothing being approved is left out.
struct MuseApprovalCard {
    let title: String
    let message: String
    /// The card can't show it whole, so it can only be rejected.
    let rejectOnly: Bool

    init(_ params: MuseFrame, cwd: String) {
        let tool = params["toolName"] as? String ?? "tool"
        let raw = params["rawArgs"] as? String ?? ""
        var args = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? MuseFrame ?? (raw.isEmpty ? [:] : ["arguments": raw])
        var subject = params["subject"] as? MuseFrame ?? [:]
        let kind = subject.removeValue(forKey: "kind") as? String ?? ""
        subject.removeValue(forKey: "toolName")
        var name = tool, action = "", context: [String] = [], unclear: String?, part = ""

        func folder(_ root: String) -> String {
            guard let directory = args.removeValue(forKey: "workdir") as? String, !directory.isEmpty else { return root }
            return Self.resolved(directory, in: root)
        }
        /// An argument the card already says in other words.
        func said(_ key: String, _ value: String) { if args[key] as? String == value { args.removeValue(forKey: key) } }

        switch kind {
        case "shell":
            action = subject.removeValue(forKey: "command") as? String ?? args["command"] as? String ?? ""
            said("command", action)
            // Text typed into a running command ends in the newline that sends it.
            if let chars = args["chars"] as? String, String(chars.reversed().drop(while: \.isNewline).reversed()) == action {
                args.removeValue(forKey: "chars")
            }
            context.append("Folder: \(folder(subject.removeValue(forKey: "workspaceRoot") as? String ?? cwd))")
            // A command of several parts is approved a part at a time.
            let stages = subject.removeValue(forKey: "stages") as? [MuseFrame] ?? []
            let current = (params["currentRequirementId"] as? MuseFrame)?["sourceIndex"] as? Int
            if stages.count > 1, let stage = stages.first(where: { ($0["requirementId"] as? MuseFrame)?["sourceIndex"] as? Int == current }),
               let position = stage["position"] as? Int, let words = stage["argv"] as? [String] {
                context.append("Part \(position) of \(stages.count): \(words.joined(separator: " "))")
                // In the title too: it stays in view, while a long command pushes the line under the card's fold.
                part = ", part \(position) of \(stages.count)"
            }
            var more: [String] = []
            if args["sandbox_permissions"] as? String == "require_escalated" { more.append("outside the sandbox") }
            if ["require_escalated", "use_default"].contains(args["sandbox_permissions"] as? String) { args.removeValue(forKey: "sandbox_permissions") }
            if let sockets = args["unix_socket_paths"] as? [String] {
                args.removeValue(forKey: "unix_socket_paths")
                if !sockets.isEmpty { more.append("Unix sockets \(sockets.map { Self.visible($0) }.joined(separator: ", "))") }
            }
            if !more.isEmpty { context.append("More access: \(more.joined(separator: "; "))") }
            if let reason = args.removeValue(forKey: "description") as? String, !reason.isEmpty { context.append("Reason: \(reason)") }
            // How long it is waited on and how much is read back change nothing it does.
            for key in ["yield_time_ms", "timeout_ms", "max_output_tokens"] { args.removeValue(forKey: key) }
            if action.isEmpty { unclear = "Muse Code didn't say what it wants to run, so it can only be rejected." }
        case "fileAccess":
            action = subject.removeValue(forKey: "path") as? String ?? ""
            let access = subject.removeValue(forKey: "access") as? String
            if access == "write" { name = "edit" } else if access == "read" { name = "read" }
            else if let access { context.append("Access: \(access)") }
            context.insert("Folder: \(cwd)", at: 0)
            if let path = args["path"] as? String, Self.resolved(path, in: cwd) == Self.resolved(action, in: cwd) {
                args.removeValue(forKey: "path")
            }
            if action.isEmpty { unclear = "Muse Code didn't say which file it wants, so it can only be rejected." }
        case "network":
            let origin = subject.removeValue(forKey: "origin") as? MuseFrame
            if let command = origin?["command"] as? String {
                action = command
                said("command", command)
                context.append("Folder: \(folder(cwd))")
            } else if let address = origin?["url"] as? String {
                action = address
                said("url", address)
            }
            let scheme = (subject.removeValue(forKey: "protocol") as? String).map { "\($0)://" } ?? ""
            let port = (subject.removeValue(forKey: "port") as? Int).map { ":\($0)" } ?? ""
            if let host = subject.removeValue(forKey: "host") as? String { context.append("Network: \(scheme)\(host)\(port)") }
            if let reason = args.removeValue(forKey: "description") as? String, !reason.isEmpty { context.append("Reason: \(reason)") }
        case "unixSocket":
            action = (subject.removeValue(forKey: "path") as? String).map { Self.visible($0) } ?? ""
            context.append("Network: Unix socket")
        case "process":
            action = subject.removeValue(forKey: "target") as? String ?? ""
            context.append("Access: \(subject.removeValue(forKey: "access") as? String ?? "control") this process")
        case "tool":
            let parts = tool.components(separatedBy: "__")
            if parts.count >= 3, parts[0] == "mcp" {
                name = parts[1]
                action = "Allow the \(parts[1]) MCP server to run tool \"\(parts.dropFirst(2).joined(separator: "__"))\"?"
            }
        default:
            action = "Muse Code asks for something Shepherd doesn't recognize" + (kind.isEmpty ? "." : " (\(kind)).")
        }

        var rest = Self.lines(subject)
        if let extra = params["cuaCardFacts"] as? MuseFrame { rest += Self.lines(extra) }
        if let edits = args["edits"] as? [MuseFrame], !edits.isEmpty {
            args.removeValue(forKey: "edits")
            rest += Self.lines(args)
            for (index, edit) in edits.enumerated() {
                rest.append("Edit \(index + 1) of \(edits.count)")
                // What is found reads before what replaces it.
                rest += ["find", "replace"].flatMap { key in Self.lines(edit.filter { $0.key == key }) }
                rest += Self.lines(edit.filter { !["find", "replace"].contains($0.key) })
            }
        } else {
            rest += Self.lines(args)
        }

        // Everything here is Muse Code's or the model's: nothing in it may reorder or hide what is around it.
        action = Self.visible(action, keeping: "\n\t")
        context = context.map { Self.visible($0, keeping: "\n\t") }
        rest = rest.map { Self.visible($0, keeping: "\n\t") }
        title = Self.visible("Muse Code: \(name)\(part)")
        let whole = ([action] + context + rest).filter { !$0.isEmpty }.joined(separator: "\n")
        let refusal = unclear ?? (CodexBridge.fits(whole) && title.count <= CodexBridge.titleLimit ? nil
            : "This is too long to show whole, so it can only be rejected.")
        rejectOnly = refusal != nil
        message = refusal.map { refusal in
            let shown = ([refusal] + context.map { CodexBridge.clip($0, 1_000) } + [action] + rest).filter { !$0.isEmpty }
            return CodexBridge.clip(shown.joined(separator: "\n"), CodexBridge.messageLimit)
        } ?? whole
    }

    /// Only the dots are resolved: `standardizedFileURL` would also rewrite `/private/tmp`.
    private static func resolved(_ path: String, in root: String) -> String {
        URL(fileURLWithPath: path, relativeTo: URL(fileURLWithPath: root, isDirectory: true)).absoluteURL.standardized.path
    }

    /// "Name: value" for each, by name; text of several lines starts under its name.
    private static func lines(_ fields: MuseFrame) -> [String] {
        fields.keys.sorted().compactMap { key in
            guard let value = fields[key], !(value is NSNull), (value as? [Any])?.isEmpty != true,
                  (value as? MuseFrame)?.isEmpty != true else { return nil }
            var text = (value as? String) ?? (value as? [String])?.joined(separator: ", ") ?? json(value)
            let words = key.replacingOccurrences(of: "_", with: " ")
            let label = words.prefix(1).uppercased() + words.dropFirst()
            if text.isEmpty { return "\(label): (empty)" }
            while text.last == "\n" || text.last == "\r\n" { text.removeLast() }
            return text.unicodeScalars.contains("\n") ? "\(label):\n\(text)" : "\(label): \(text)"
        }
    }

    private static func json(_ value: Any) -> String {
        let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed])
        return data.map { String(decoding: $0, as: UTF8.self) } ?? "\(value)"
    }

    /// Text comes unescaped: what wouldn't show, or would reorder what does, is written out.
    private static func visible(_ text: String, keeping: String = "") -> String {
        text.unicodeScalars.map { scalar in
            if keeping.unicodeScalars.contains(scalar) { return String(scalar) }
            return switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: "\\u{\(String(scalar.value, radix: 16))}"
            default: String(scalar)
            }
        }.joined()
    }
}
