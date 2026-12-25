import Foundation

/// A permission request shown in the thread.
struct AntigravityPermission {
    let request: Any
    let allow: String?
    let reject: String?
}

/// An `elicitation/create` form, asked one field at a time. One with no fields only asks to go ahead.
struct AntigravityQuestion {
    struct Field {
        enum Kind { case text, number, integer, boolean, choice, list }
        var name: String
        var title: String
        var kind: Kind
        /// What the person reads, and the value it stands for.
        var choices: [(label: String, value: String)] = []
        var required: Bool
        var minimum: Double?
        var maximum: Double?

        init?(name: String, schema: AntigravityFrame, required: Bool) {
            self.name = name
            self.required = required
            title = schema["title"] as? String ?? schema["description"] as? String ?? name
            minimum = (schema["minimum"] ?? schema["minItems"]) as? Double
            maximum = (schema["maximum"] ?? schema["maxItems"]) as? Double
            func listed(_ values: Any?, _ titled: Any?) -> [(label: String, value: String)] {
                if let values = values as? [String] { return values.map { ($0, $0) } }
                return (titled as? [AntigravityFrame] ?? []).compactMap { option in
                    (option["const"] as? String).map { (option["title"] as? String ?? $0, $0) }
                }
            }
            switch schema["type"] as? String {
            case "string":
                choices = listed(schema["enum"], schema["oneOf"])
                kind = choices.isEmpty ? .text : .choice
            case "number": kind = .number
            case "integer": kind = .integer
            case "boolean": kind = .boolean
            case "array":
                guard let items = schema["items"] as? AntigravityFrame else { return nil }
                choices = listed(items["enum"], items["anyOf"])
                guard !choices.isEmpty || items["type"] as? String == "string" else { return nil }
                kind = .list
            default: return nil
            }
        }

        private func within(_ value: Double) -> Bool { value >= (minimum ?? -Double.infinity) && value <= (maximum ?? Double.infinity) }

        func value(of label: String) -> String? {
            choices.first { $0.label == label }?.value ?? choices.first { $0.value == label }?.value
                ?? choices.first { $0.label.caseInsensitiveCompare(label) == .orderedSame }?.value
                ?? choices.first { $0.value.caseInsensitiveCompare(label) == .orderedSame }?.value
        }

        /// The choices a typed answer names, each once: by label, value or number, separated by commas or new lines. A label
        /// can hold a comma itself, so the longest one that fits is taken. Nil when some of it names no choice.
        private func picked(in text: String) -> [String]? {
            /// What follows a name that ends at `end`; nil when the name goes on.
            func remainder(after end: String.Index) -> Substring? {
                let tail = text[end...].drop { $0.isWhitespace && !$0.isNewline }
                guard let next = tail.first else { return tail }
                return next == "," || next.isNewline ? tail.drop { $0 == "," || $0.isWhitespace } : nil
            }
            let names = choices.map { (name: $0.label, value: $0.value) } + choices.map { (name: $0.value, value: $0.value) }
            var values = [String](), left = text.drop { $0 == "," || $0.isWhitespace }
            while !left.isEmpty {
                var best: (value: String, length: Int, exact: Bool, rest: Substring)?
                for (name, value) in names where !name.isEmpty {
                    guard let range = left.range(of: name, options: [.anchored, .caseInsensitive]),
                          let rest = remainder(after: range.upperBound) else { continue }
                    let length = left[range].count, exact = left[range] == name
                    if let best, best.length > length || (best.length == length && (best.exact || !exact)) { continue }
                    best = (value, length, exact, rest)
                }
                if best == nil {
                    let digits = left.prefix { $0.isASCII && $0.isNumber }
                    if let number = Int(digits), choices.indices.contains(number - 1), let rest = remainder(after: digits.endIndex) {
                        best = (choices[number - 1].value, digits.count, true, rest)
                    }
                }
                guard let best else { return nil }
                if !values.contains(best.value) { values.append(best.value) }
                left = best.rest
            }
            return values
        }

        /// The card's rows are picked together: a list of named choices.
        var bounds: AntigravityFrame? {
            guard kind == .list, !choices.isEmpty else { return nil }
            var bounds = AntigravityFrame()
            bounds["minimum"] = minimum.flatMap { Int(exactly: $0) }
            bounds["maximum"] = maximum.flatMap { Int(exactly: $0) }
            return bounds
        }

        /// The picked rows as the schema types them; nil when they don't fit.
        func parse(picked labels: [String]) -> Any? {
            let values = labels.compactMap(value(of:))
            guard kind == .list, values.count == labels.count, within(Double(values.count)) else { return nil }
            return values
        }

        /// The answer as the schema types it; nil when it doesn't fit.
        func parse(_ text: String) -> Any? {
            switch kind {
            case .text: return text
            case .number: return Double(text).flatMap { $0.isFinite && within($0) ? $0 : nil }
            case .integer: return Int(text).flatMap { within(Double($0)) ? $0 : nil }
            case .boolean:
                if text == "Yes" { return true }
                if text == "No" { return false }
                return nil
            case .choice: return value(of: text)
            case .list:
                let values: [String]? = choices.isEmpty
                    ? text.split(whereSeparator: { $0 == "," || $0.isNewline })
                        .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    : picked(in: text)
                guard let values, within(Double(values.count)) else { return nil }
                return values
            }
        }
    }

    let request: Any
    let message: String
    let fields: [Field]
    var answers: AntigravityFrame = [:]
    var index = 0
}

extension AntigravityBridge {
    private func selected(_ option: String?) -> AntigravityFrame {
        guard let option else { return ["outcome": ["outcome": "cancelled"]] }
        return ["outcome": ["outcome": "selected", "optionId": option]]
    }

    /// Full access answers with the one-time allow and shows nothing. Never an `always` option, which agy could save.
    func permission(_ request: Any, _ params: AntigravityFrame) throws {
        let options = params["options"] as? [AntigravityFrame] ?? []
        func option(_ kind: String) -> String? { options.first { $0["kind"] as? String == kind }?["optionId"] as? String }
        let allow = option("allow_once")
        if stopDeadline != nil { return try answerServer(request, selected(nil)) }
        // The request may be the first word of the call, so it joins the thread's row too. A call made while the
        // conversation opens gets no row: its updates are not shown either.
        let call = params["toolCall"] as? AntigravityFrame ?? [:]
        if ready { try toolCall(call) }
        if configuration.fullAccess, let allow { return try answerServer(request, selected(allow)) }
        var tool = (call["toolCallId"] as? String).flatMap { tools[$0] } ?? AntigravityTool()
        tool.merge(call)
        let id = UUID().uuidString
        // agy's and the model's own words: nothing in them may reorder or hide what is around it.
        var title = CodexBridge.visible("Antigravity: \(tool.title ?? tool.name)")
        var message = CodexBridge.visible(try Self.detail(tool), keeping: "\n\t")
        // Only what the person can read whole may be allowed. A card past the host's size could not be answered at all.
        let whole = CodexBridge.fits(message) && title.count <= CodexBridge.titleLimit && title.utf8.count <= 4 * CodexBridge.titleLimit
        if !whole {
            title = ToolHookAnswer.clip(title, CodexBridge.titleLimit)
            message = ToolHookAnswer.clip("This is too long to show whole, so it can only be rejected.\n" + message, CodexBridge.messageLimit)
        }
        permissions[id] = AntigravityPermission(request: request, allow: whole ? allow : nil, reject: option("reject_once"))
        try host(["type": "extension_ui_request", "id": id, "method": "select", "title": title, "message": message,
                  "options": whole && allow != nil ? ["Reject", "Allow once"] : ["Reject"]])
    }

    /// The whole command, path or change the person is asked about.
    static func detail(_ tool: AntigravityTool) throws -> String {
        var parts = [String]()
        if let command = tool.command { parts.append(command) }
        parts += tool.locations.compactMap { $0["path"] as? String }
        for diff in tool.diffs {
            if let path = diff["path"] as? String, !parts.contains(path) { parts.append(path) }
            if let old = diff["oldText"] as? String { parts.append("Old:\n" + old) }
            if let new = diff["newText"] as? String { parts.append("New:\n" + new) }
        }
        if tool.command == nil, tool.diffs.isEmpty, let input = tool.input, JSONSerialization.isValidJSONObject(input) {
            let data = try JSONSerialization.data(withJSONObject: input, options: [.sortedKeys, .withoutEscapingSlashes])
            parts.append(String(decoding: data, as: UTF8.self))
        }
        return parts.isEmpty ? tool.text : parts.joined(separator: "\n")
    }

    // MARK: - Questions

    func elicitation(_ request: Any, _ params: AntigravityFrame) throws {
        if stopDeadline != nil { return try answerServer(request, ["action": "cancel"]) }
        let schema = params["requestedSchema"] as? AntigravityFrame ?? [:]
        let listed = schema.given("properties")
        let properties = listed as? AntigravityFrame ?? [:]
        let required = schema["required"] as? [String] ?? []
        // JSON objects keep no order, so the required fields lead, then the rest by name.
        let names = required.filter { properties[$0] != nil } + properties.keys.filter { !required.contains($0) }.sorted()
        let fields = names.compactMap { name in
            (properties[name] as? AntigravityFrame).flatMap {
                AntigravityQuestion.Field(name: name, schema: $0, required: required.contains(name))
            }
        }
        guard params["mode"] as? String ?? "form" == "form", listed == nil || listed is AntigravityFrame, fields.count == properties.count else {
            try answerServer(request, ["action": "decline"])
            // Without the address or agy's words: they can hold secrets.
            return try notice("Antigravity asked something Shepherd can't show, so it was declined.")
        }
        try ask(AntigravityQuestion(request: request, message: params["message"] as? String ?? "Antigravity", fields: fields))
    }

    private func ask(_ question: AntigravityQuestion, problem: String? = nil) throws {
        let id = UUID().uuidString
        questions[id] = question
        guard question.index < question.fields.count else {
            return try host(["type": "extension_ui_request", "id": id, "method": "select", "title": "Antigravity",
                             "message": question.message, "options": ["Decline", "Accept"]])
        }
        let field = question.fields[question.index]
        var detail = [question.message]
        if let problem { detail.append(problem) }
        var frame: AntigravityFrame = ["type": "extension_ui_request", "id": id, "method": "input", "title": field.title]
        switch field.kind {
        case .choice:
            frame["method"] = "select"
            frame["options"] = field.choices.map { $0.label }
        case .boolean:
            frame["method"] = "select"
            frame["options"] = ["Yes", "No"]
        case .list:
            if let bounds = field.bounds {
                // One pick is a select to a client that knows no more; a minimum above one can only be typed there.
                if field.minimum ?? 0 > 1 {
                    frame["placeholder"] = "Enter choices or their numbers, separated by commas"
                } else {
                    frame["method"] = "select"
                }
                frame["options"] = field.choices.map { $0.label }
                frame["multiple"] = bounds
            } else {
                frame["placeholder"] = "Enter answers separated by commas"
            }
        case .text, .number, .integer:
            frame["placeholder"] = "Enter an answer"
        }
        frame["message"] = detail.joined(separator: "\n")
        try host(frame)
    }

    /// An answer to a dialog no longer open does nothing: it can't allow a later request.
    func answer(_ frame: AntigravityFrame) throws {
        guard let id = frame["id"] as? String else { return }
        let cancelled = frame["cancelled"] as? Bool == true
        let value = cancelled ? nil : frame["value"] as? String
        let values = cancelled ? nil : frame["values"] as? [String]
        if let permission = permissions.removeValue(forKey: id) {
            return try answerServer(permission.request, selected(value == "Allow once" ? permission.allow ?? permission.reject : permission.reject))
        }
        guard var question = questions.removeValue(forKey: id) else { return }
        if let values, question.index < question.fields.count {
            let field = question.fields[question.index]
            guard let parsed = field.parse(picked: values) else { return try ask(question, problem: "That answer doesn't fit. Try again.") }
            question.answers[field.name] = parsed
            return try advance(question)
        }
        guard let value else { return try answerServer(question.request, ["action": "cancel"]) }
        guard question.index < question.fields.count else {
            return try answerServer(question.request, value == "Accept" ? ["action": "accept", "content": AntigravityFrame()] : ["action": "decline"])
        }
        let field = question.fields[question.index]
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            if field.required { return try ask(question, problem: "An answer is required.") }
        } else if let parsed = field.parse(text) {
            question.answers[field.name] = parsed
        } else {
            return try ask(question, problem: "That answer doesn't fit. Try again.")
        }
        try advance(question)
    }

    private func advance(_ question: AntigravityQuestion) throws {
        var question = question
        question.index += 1
        if question.index < question.fields.count { return try ask(question) }
        try answerServer(question.request, ["action": "accept", "content": question.answers])
    }

    /// Answers what agy waits on, and takes the cards with it: one the host couldn't show is only removed this way.
    func cancelDialogs() throws {
        let cards = Array(permissions.keys) + Array(questions.keys)
        let asked = permissions.values.map(\.request)
        permissions.removeAll()
        for request in asked { try answerServer(request, selected(nil)) }
        let forms = questions.values.map(\.request)
        questions.removeAll()
        for request in forms { try answerServer(request, ["action": "cancel"]) }
        for card in cards { try host(["type": "extension_ui_withdraw", "id": card]) }
    }
}
