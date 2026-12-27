import Foundation
import ShepherdProtocol
import ShepherdRemote

/// `ask_user` for a Kestrel thread, as `shepherd-ask.ts` gives pi's: one question, with options (and pictures beside
/// them) when it has a few answers, shown as the thread's question dock and under Needs you; the call waits for the
/// answer, and a dismissal is reported, never invented.
enum KestrelAsk {
    static let maxQuestionBytes = 300
    static let maxDetailsBytes = 1600
    static let maxOptionBytes = 256
    static let maxOptions = 6
    static let maxPictureText = 512
    static let freeAnswer = "Say anything"

    static let tool = RPCHostTool(
        name: "ask_user",
        description: "Ask the person using this thread a question and wait for their answer. Use it whenever your next step "
            + "depends on a decision that is theirs, even at the end of your work, rather than ending your reply with the "
            + "question; do not guess. Give options when the question has a few possible answers (they can still answer "
            + "in their own words), with their tradeoffs in details; omit them for free text. One question per call.",
        parameters: .object([
            "type": .string("object"),
            "additionalProperties": .bool(false),
            "required": .array([.string("question")]),
            "properties": .object([
                "question": .object(["type": .string("string"), "minLength": .number(1), "maxLength": .number(Double(maxQuestionBytes)),
                                     "description": .string("One short sentence: the decision you need.")]),
                "details": .object(["type": .string("string"), "maxLength": .number(Double(maxDetailsBytes)),
                                    "description": .string("Background needed to decide, including each option's tradeoff, a few sentences, shown folded under the question.")]),
                "options": .object(["type": .string("array"), "minItems": .number(1), "maxItems": .number(Double(maxOptions)),
                                    "items": .object(["type": .string("string"), "minLength": .number(1), "maxLength": .number(Double(maxOptionBytes))]),
                                    "description": .string("A few possible answers, when it has them.")]),
                "pictures": .object(["type": .string("array"), "items": .object(["type": .string("string")]),
                                     "description": .string("Per option (\"\" if none): \"<design>/<board>.dc.html@x,y,w,h\" (crop optional, CSS px) or image path; options then \"Name: description\"")]),
                "recommended": .object(["type": .string("string"), "description": .string("The option you recommend.")]),
                "short": .object(["type": .string("string"), "maxLength": .number(120),
                                  "description": .string("What you need in 1-3 words, shown beside the thread while you wait.")]),
            ]),
        ]))

    static func call(id: String, arguments: JSONValue, features: KestrelFeatures, answer: @escaping (String, Bool) -> Void) {
        let question = arguments["question"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let details = arguments["details"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var options: [String] = []
        for option in arguments["options"]?.arrayValue ?? [] {
            guard let text = option.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
                  !options.contains(text) else { continue }
            options.append(text)
        }
        guard !question.isEmpty, question.utf8.count <= maxQuestionBytes, details.utf8.count <= maxDetailsBytes,
              options.count <= maxOptions, options.allSatisfy({ $0.utf8.count <= maxOptionBytes }) else {
            answer("ask_user needs a one-sentence question of at most 300 bytes (put background in details, at most 1600) and at most 6 options of 256 bytes each.", true)
            return
        }
        let choices = options.filter { $0 != freeAnswer }
        let specs = pictureSpecs(arguments["pictures"]?.arrayValue, count: choices.count, cwd: features.cwd)
        let shown = offered(choices, pictures: specs != nil, recommended: arguments["recommended"]?.stringValue)
        let note = specs?.contains(where: { spec in spec?.path.map { !nearby($0, cwd: features.cwd) } ?? false }) == true
            ? " (A picture from an image path shows only from this thread's folder, Shepherd's captures, a design's exports or the temp folder.)"
            : ""
        let text = details.isEmpty ? question : question.replacingOccurrences(of: #"\s*\n\s*"#, with: " ", options: .regularExpression) + "\n\n" + details
        var title = text
        if !choices.isEmpty {
            title += "\n\nOptions:\n" + json(shown.options)
            if let specs { title += "\n\nPictures:\n" + json(specs) }
        }
        let dialogID = "ask-" + id
        features.onCancel(id) { [weak features] in features?.withdrawDialog(id: dialogID) }
        features.openDialog(id: dialogID, method: "input", title: title, placeholder: choices.isEmpty ? nil : freeAnswer) { reply in
            guard case .value(let raw) = reply else {
                answer("The person did not answer (the question was dismissed). Do not treat this as an answer." + note, false)
                return
            }
            // A picked option comes back as it was shown; the agent hears the option's name.
            let picked = shown.options.firstIndex(of: raw).map { shown.names[$0] } ?? raw
            answer("The person answered: \(picked)\(note)", false)
        }
    }

    /// Another harness's own options as the dock shows ask_user's: each label over its description.
    static func offered(_ options: [[String: Any]]) -> (shown: [String], labels: [String]) {
        let labels = options.compactMap { option in (option["label"] as? String).map { ($0, option["description"] as? String ?? "") } }
        let shown = labels.map { label, description in
            let detail = description.trimmingCharacters(in: .whitespacesAndNewlines)
            return detail.isEmpty ? label : label + "\n" + detail
        }
        return (shown.map { $0.count > 512 ? String($0.prefix(512)) + "…" : $0 }, labels.map(\.0))
    }

    private static func json<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
    }

    /// One option's picture as Shepherd reads it (`QuestionPictureSpec`): a board, cropped or whole, or an image file.
    struct PictureSpec: Encodable, Equatable {
        var design: String?
        var board: String?
        var path: String?
        var crop: [Double]?
    }

    /// Each option's picture: a board from "<design>/<board>.dc.html@x,y,w,h", or an image path (resolved against the
    /// thread's folder). Nil when no option has one.
    static func pictureSpecs(_ raw: [JSONValue]?, count: Int, cwd: String) -> [PictureSpec?]? {
        guard let raw else { return nil }
        let specs: [PictureSpec?] = (0..<count).map { index in
            guard index < raw.count, var text = raw[index].stringValue, text.utf8.count <= maxPictureText else { return nil }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            var crop: [Double]?
            if let at = text.range(of: #"@(-?\d+(?:\.\d+)?),(-?\d+(?:\.\d+)?),(\d+(?:\.\d+)?),(\d+(?:\.\d+)?)$"#, options: .regularExpression) {
                let box = text[at].dropFirst().split(separator: ",").compactMap { Double($0) }
                text = String(text[..<at.lowerBound])
                guard box.count == 4, box.allSatisfy(\.isFinite), box[0] >= 0, box[1] >= 0,
                      box[2] > 0, box[3] > 0 else { return nil }
                crop = box
            } else if text.contains("@") && text.contains(",") {
                return nil
            }
            if let slash = text.firstIndex(of: "/"), slash > text.startIndex, !text.hasPrefix("."), text.hasSuffix(".dc.html") {
                return PictureSpec(design: String(text[..<slash]), board: String(text[text.index(after: slash)...]), crop: crop)
            }
            let path = URL(fileURLWithPath: text, relativeTo: URL(fileURLWithPath: cwd, isDirectory: true)).standardizedFileURL.path
            return PictureSpec(path: path, crop: crop)
        }
        return specs.contains { $0 != nil } ? specs : nil
    }

    /// Whether `file` is (after symlinks) inside the thread's folder or the temporary folder.
    static func nearby(_ file: String, cwd: String) -> Bool {
        let target = URL(fileURLWithPath: file).resolvingSymlinksInPath().path
        guard FileManager.default.fileExists(atPath: target) else { return false }
        return [cwd, NSTemporaryDirectory(), "/tmp"].contains { root in
            let real = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
            return target.hasPrefix(real.hasSuffix("/") ? real : real + "/")
        }
    }

    /// Keep choice boundaries stable even if a requested picture fails to render.
    /// Both the worker override and the lead answer against these same strings.
    static func consultationOptions(_ prompt: WorkerConsultation.Prompt) -> [String] {
        guard prompt.pictures.contains(where: { !$0.isEmpty }) else { return prompt.options }
        return offered(prompt.options, pictures: true, recommended: nil).options
    }

    /// The options as the dock shows them: with pictures, "Name: description" becomes the name over its description;
    /// the recommended one ends its first line with "(Recommended)". `names` is what the agent hears for each.
    static func offered(_ choices: [String], pictures: Bool, recommended: String?) -> (options: [String], names: [String]) {
        let pick = recommended?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let tag = #"\s*\(recommended\)\s*$"#
        func untagged(_ text: String) -> String {
            text.replacingOccurrences(of: tag, with: "", options: [.regularExpression, .caseInsensitive])
        }
        var names: [String] = []
        let options = choices.map { choice -> String in
            var lines = choice.components(separatedBy: "\n")
            var name = lines.removeFirst()
            var description = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if pictures, description.isEmpty, let colon = name.range(of: ": "), colon.lowerBound > name.startIndex {
                description = String(name[colon.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                name = String(name[..<colon.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if pictures { names.append(untagged(name)) }
            else {
                var parts = choice.components(separatedBy: "\n")
                parts[0] = untagged(parts[0])
                names.append(parts.joined(separator: "\n"))
            }
            let tagged = name.range(of: tag, options: [.regularExpression, .caseInsensitive]) != nil
            let marked = !pick.isEmpty && (pick == choice || pick == name || pick == untagged(name)) && !tagged ? "\(name) (Recommended)" : name
            let option = description.isEmpty ? marked : "\(marked)\n\(description)"
            return option.utf8.count <= maxOptionBytes ? option : choice
        }
        return (options, names)
    }
}
