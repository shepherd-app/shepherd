import Foundation
import ShepherdProtocol

/// A question `codex app-server` is waiting on, and the card that asks the person.
struct CodexQuestion {
    enum Kind {
        /// Allow once or reject: what Codex is told for each, and when the question is taken back.
        case approval(allow: CodexFrame, reject: CodexFrame)
        /// `item/tool/requestUserInput`, one card a question.
        case input(questions: [CodexFrame], answers: CodexFrame)
        /// An MCP server's form, one card a field.
        case form(server: String, message: String, fields: [CodexField], values: CodexFrame)
        /// An MCP server's address for the person to open.
        case address
        /// `request_user_input_async`, one card a question: Codex waits for nothing, so the answers go as a message.
        case later(questions: [CodexFrame], answers: [String])
    }

    /// Codex's request id, answered once.
    let request: Any
    /// The answer when nobody will give one: a Stop, the end of a turn. Never an approval.
    let cancellation: CodexFrame
    var kind: Kind
    /// The card shown now.
    var dialog = ""

    var key: String { Self.key(request) }
    static func key(_ id: Any) -> String { (id as? String).map { "s" + $0 } ?? "n\(id)" }
}

/// One field of an MCP form the thread's cards can ask.
struct CodexField {
    enum Kind {
        case text, number, integer, choice([(label: String, value: String)]), flag
        /// Several of the choices, within the bounds.
        case list([(label: String, value: String)], minimum: Int?, maximum: Int?)
    }
    let name: String
    let label: String
    let detail: String
    let required: Bool
    let kind: Kind

    /// Nil when the cards cannot ask this form: a list of free values, a nested object, too much of either.
    static func fields(_ schema: Any?) -> [CodexField]? {
        guard let schema = schema as? CodexFrame, let properties = schema["properties"] as? CodexFrame,
              properties.count <= 16 else { return nil }
        let required = schema["required"] as? [String] ?? []
        var fields: [CodexField] = []
        // A JSON object has no order: what must be answered comes first, then by name.
        for name in properties.keys.sorted(by: { (required.contains($0) ? 0 : 1, $0) < (required.contains($1) ? 0 : 1, $1) }) {
            guard let property = properties[name] as? CodexFrame, let type = property["type"] as? String else { return nil }
            let kind: Kind
            switch type {
            case "boolean": kind = .flag
            case "number": kind = .number
            case "integer": kind = .integer
            case "string":
                if let options = property["oneOf"] as? [CodexFrame] {
                    let choices: [(label: String, value: String)] = options.compactMap { option in
                        (option["const"] as? String).map { (label: option["title"] as? String ?? $0, value: $0) }
                    }
                    guard choices.count == options.count else { return nil }
                    kind = .choice(choices)
                } else if let values = property["enum"] as? [String] {
                    let names = property["enumNames"] as? [String]
                    kind = .choice(values.indices.map { (label: names?.count == values.count ? names![$0] : values[$0], value: values[$0]) })
                } else {
                    kind = .text
                }
            case "array":
                guard let items = property["items"] as? CodexFrame else { return nil }
                let choices: [(label: String, value: String)]
                if let options = items["anyOf"] as? [CodexFrame] {
                    choices = options.compactMap { option in
                        (option["const"] as? String).map { (label: option["title"] as? String ?? $0, value: $0) }
                    }
                    guard choices.count == options.count else { return nil }
                } else if let values = items["enum"] as? [String] {
                    choices = values.map { (label: $0, value: $0) }
                } else {
                    return nil
                }
                kind = .list(choices, minimum: property["minItems"] as? Int, maximum: property["maxItems"] as? Int)
            default: return nil
            }
            let listed: [(label: String, value: String)]? = switch kind {
            case .choice(let choices), .list(let choices, _, _): choices
            default: nil
            }
            if let choices = listed,
               choices.isEmpty || choices.count > 32 || choices.contains(where: { $0.label.count > 512 }) || Set(choices.map { $0.label }).count != choices.count { return nil }
            fields.append(CodexField(name: name, label: property["title"] as? String ?? name,
                                     detail: property["description"] as? String ?? "", required: required.contains(name), kind: kind))
        }
        return fields
    }

    /// A form has no way to mark a secret, so one that reads like a secret is never asked in a plain field.
    var secret: Bool {
        "\(name) \(label)".range(of: #"password|passwd|passphrase|secret|token|credential|api[ _-]?key|private[ _-]?key"#,
                                 options: [.regularExpression, .caseInsensitive]) != nil
    }
}

extension CodexBridge {
    /// How an approval Codex asks for is settled: never in the person's name where nobody is asked.
    private enum Policy { case approve, ask, refuse }

    private var policy: Policy {
        if configuration.helper { return .refuse }
        return switch configuration.access {
        case .full: .approve
        case .restricted: .ask
        case .readOnly: .refuse
        }
    }

    /// What an approval lets Codex do.
    private struct Request {
        let tool: String
        /// The command, files or permissions themselves.
        let action: String
        /// Where, why and with what reach.
        let context: [String]
        /// Set when the request doesn't say what it is for: it is said, and can only be rejected.
        var unclear: String?
    }

    func serverRequest(_ method: String, id: Any, _ params: CodexFrame) throws {
        let legacy = method == "applyPatchApproval" || method == "execCommandApproval"
        let thread = params[legacy ? "conversationId" : "threadId"] as? String
        func line(_ name: String, _ key: String) -> String { (params[key] as? String).map { "\(name): \($0)" } ?? "" }
        let approval: (request: Request, allow: CodexFrame, reject: CodexFrame, cancel: CodexFrame)?
        switch method {
        case "item/commandExecution/requestApproval":
            // Absent from an older Codex, which only asks about commands.
            let kind = params["kind"] as? String ?? "command", input = kind == "writeStdin"
            let command = params["command"] as? String ?? ""
            let network = params["networkApprovalContext"] as? CodexFrame, host = network?["host"] as? String ?? ""
            let more = (params["additionalPermissions"] as? CodexFrame ?? [:]).filter { !($0.value is NSNull) }
            var request = Request(tool: input ? "send input to a running command" : "bash", action: command, context: [
                line("Folder", "cwd"),
                host.isEmpty ? "" : "Network: \((network?["protocol"] as? String).map { "\($0)://" } ?? "")\(host)",
                more.isEmpty ? "" : "More access: \(Self.json(more))",
                line("Reason", "reason"),
            ])
            if kind != "command", !input {
                request.unclear = "Codex asked for something Shepherd doesn't know (\(Self.clip(kind, 80))), so it can only be rejected."
            } else if command.isEmpty, input || host.isEmpty {
                request.unclear = "Codex didn't say what it wants to \(input ? "send" : "run"), so it can only be rejected."
            }
            approval = (request, ["decision": "accept"], ["decision": "decline"], ["decision": "cancel"])
        case "item/fileChange/requestApproval":
            // The request names no files; the item that asks already did.
            let item = params["itemId"] as? String ?? ""
            let files = (itemCalls[item] ?? []).map { String($0.dropFirst(item.count + 1)) }
            approval = (Request(tool: "edit", action: files.joined(separator: "\n"), context: [
                "Folder: \(configuration.cwd)", line("Also asks to write under", "grantRoot"), line("Reason", "reason"),
            ]), ["decision": "accept"], ["decision": "decline"], ["decision": "cancel"])
        case "item/permissions/requestApproval":
            let asked = (params["permissions"] as? CodexFrame ?? [:]).filter { !($0.value is NSNull) }
            let none: CodexFrame = ["permissions": CodexFrame(), "scope": "turn"]
            approval = (Request(tool: "permissions", action: Self.json(asked), context: [
                line("Folder", "cwd"), line("Reason", "reason"), "Allowing it lasts until this turn ends.",
            ]), ["permissions": asked, "scope": "turn"], none, none)
        case "applyPatchApproval", "execCommandApproval":
            let patch = method == "applyPatchApproval"
            let action = patch ? (params["fileChanges"] as? CodexFrame ?? [:]).keys.sorted().joined(separator: "\n")
                : (params["command"] as? [String] ?? []).joined(separator: " ")
            var request = Request(tool: patch ? "edit" : "bash", action: action, context: [
                line("Folder", "cwd"), line("Also asks to write under", "grantRoot"), line("Reason", "reason"),
            ])
            if action.isEmpty { request.unclear = "Codex didn't say what it wants to \(patch ? "change" : "run"), so it can only be rejected." }
            approval = (request, ["decision": "approved"],
                        ["decision": ["denied": ["rejection": "Not allowed in this thread."]]], ["decision": "abort"])
        case "mcpServer/elicitation/request", "item/tool/requestUserInput":
            approval = nil
        default:
            return try unsupported(method, id: id)
        }
        // Only this thread's own questions are answered.
        guard let thread, thread == threadID else { return try unsupported(method, id: id, say: false) }
        // One for a turn that is over or being stopped gets no card and no approval.
        let asking = params["turnId"] as? String
        let over = asking.map { hasEnded($0) || $0 == stoppedTurn } ?? false

        if let approval {
            let question = CodexQuestion(request: id, cancellation: approval.cancel,
                                         kind: .approval(allow: approval.allow, reject: approval.reject))
            if over { return try reply(id, approval.cancel) }
            return try decide(question, approval.request)
        }
        if method == "item/tool/requestUserInput" { return try ask(id, params, over: over) }
        try elicit(id, params, over: over)
    }

    private func decide(_ question: CodexQuestion, _ request: Request) throws {
        guard case .approval(let allow, let reject) = question.kind else { return }
        switch policy {
        case .approve: try reply(question.request, allow)
        case .refuse: try reply(question.request, reject)
        case .ask:
            // Codex's and the model's own words: nothing in them may reorder or hide what is around it.
            let title = Self.visible("Codex: \(request.tool)"), action = Self.visible(request.action, keeping: "\n\t")
            let context = request.context.filter { !$0.isEmpty }.map { Self.visible($0, keeping: "\n\t") }
            let whole = ([action] + context).filter { !$0.isEmpty }.joined(separator: "\n")
            // Only what the person can read whole may be allowed.
            let refusal = request.unclear ?? (Self.fits(whole) && title.count <= Self.titleLimit ? nil
                : "This is too long to show whole, so it can only be rejected.")
            guard let refusal else {
                return try show(question, ["method": "select", "title": title, "message": whole, "options": ["Reject", "Allow once"]])
            }
            var question = question
            question.kind = .approval(allow: reject, reject: reject)
            let shown = [refusal] + context.map { Self.clip($0, 1_000) } + [action]
            try show(question, ["method": "select", "title": title, "options": ["Reject"],
                                "message": shown.filter { !$0.isEmpty }.joined(separator: "\n")])
        }
    }

    static let titleLimit = 1_000, messageLimit = 8_000
    /// Whether a card shows `message` whole, within the host's own limit too.
    static func fits(_ message: String) -> Bool { message.count <= messageLimit && message.utf8.count <= 4 * messageLimit }

    /// Text comes unescaped: what wouldn't show, or would reorder what does, is written out.
    static func visible(_ text: String, keeping: String = "") -> String {
        text.unicodeScalars.map { scalar in
            if keeping.unicodeScalars.contains(scalar) { return String(scalar) }
            return switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: "\\u{\(String(scalar.value, radix: 16))}"
            default: String(scalar)
            }
        }.joined()
    }

    private func ask(_ id: Any, _ params: CodexFrame, over: Bool) throws {
        let none: CodexFrame = ["answers": CodexFrame()]
        let questions = params["questions"] as? [CodexFrame] ?? []
        // The host stops a helper that opens a card.
        if over || configuration.helper || questions.isEmpty { return try reply(id, none) }
        if questions.contains(where: { $0["isSecret"] as? Bool == true }) {
            try reply(id, none)
            return try notice("Codex asked for a secret, which Shepherd can't take here, so the question was declined.")
        }
        try next(CodexQuestion(request: id, cancellation: none, kind: .input(questions: questions, answers: [:])))
    }

    private func elicit(_ id: Any, _ params: CodexFrame, over: Bool) throws {
        func action(_ action: String, _ content: Any = NSNull()) -> CodexFrame {
            ["action": action, "content": content, "_meta": NSNull()]
        }
        let server = params["serverName"] as? String ?? "MCP server"
        let message = params["message"] as? String ?? ""
        let meta = params["_meta"] as? CodexFrame
        if meta?["codex_approval_kind"] as? String == "mcp_tool_call", params["mode"] as? String == "form",
           CodexField.fields(params["requestedSchema"])?.isEmpty == true {
            // Codex's own prompt before a tool call, which has nothing to fill in. No `persist`, so it is never remembered.
            let question = CodexQuestion(request: id, cancellation: action("cancel"),
                                         kind: .approval(allow: action("accept"), reject: action("decline")))
            if over { return try reply(id, action("cancel")) }
            let arguments = (meta?["tool_params"] as? CodexFrame).map(Self.json) ?? ""
            return try decide(question, Request(tool: server, action: [message, arguments].filter { !$0.isEmpty }.joined(separator: "\n"),
                                                  context: []))
        }
        if over { return try reply(id, action("cancel")) }
        if configuration.helper { return try reply(id, action("decline")) }
        if params["mode"] as? String == "url" {
            guard let address = params["url"] as? String, address.utf8.count <= 4096,
                  ["http", "https"].contains(URL(string: address)?.scheme?.lowercased() ?? "") else {
                try reply(id, action("decline"))
                return try notice("The MCP server \(Self.clip(server, 64)) asked to open an address Shepherd can't show, so it was declined.")
            }
            // Shepherd opens nothing: the person has the whole address, and says when they have opened it.
            return try show(CodexQuestion(request: id, cancellation: action("cancel"), kind: .address),
                            ["method": "select", "title": Self.visible("Codex: \(server) asks you to open an address"),
                             "message": [Self.visible(Self.clip(message, 2_000), keeping: "\n\t"), Self.visible(address)].filter { !$0.isEmpty }.joined(separator: "\n\n"),
                             "options": ["Decline", "I opened it"]])
        }
        guard let fields = CodexField.fields(params["requestedSchema"]), !fields.contains(where: \.secret) else {
            try reply(id, action("decline"))
            return try notice("The MCP server \(Self.clip(server, 64)) asked for something Shepherd can't take here, so it was declined.")
        }
        try next(CodexQuestion(request: id, cancellation: action("cancel"),
                               kind: .form(server: server, message: message, fields: fields, values: [:])))
    }

    /// The next card of a question with several parts, or its answer once every part has one.
    private func next(_ question: CodexQuestion) throws {
        switch question.kind {
        case .input(let questions, let answers):
            guard let current = questions.first(where: { answers[$0["id"] as? String ?? ""] == nil }) else {
                return try reply(question.request, ["answers": answers])
            }
            let options = KestrelAsk.offered(current["options"] as? [CodexFrame] ?? []).shown
            var card: CodexFrame = ["title": current["question"] as? String ?? "Codex"]
            card["method"] = "input"
            if options.isEmpty {
                card["placeholder"] = "Enter an answer"
            } else if current["isOther"] as? Bool == true {
                // As ask_user offers its own: options over a field for the person's words, so both draw the same.
                card["options"] = options
                card["placeholder"] = KestrelAsk.freeAnswer
            } else {
                card["method"] = "select"
                card["options"] = options
            }
            try show(question, card)
        case .form(let server, let message, let fields, let values):
            guard !fields.isEmpty else {
                return try show(question, ["method": "select", "title": "Codex: \(server)", "message": message,
                                           "options": Self.fits(message) ? ["Decline", "Accept"] : ["Decline"]])
            }
            guard let field = fields.first(where: { values[$0.name] == nil }) else {
                let content = values.filter { !($0.value is NSNull) }
                return try reply(question.request, ["action": "accept", "content": content, "_meta": NSNull()])
            }
            var card: CodexFrame = ["method": "input", "title": "Codex: \(server): \(field.label)",
                                    "message": [message, field.detail].filter { !$0.isEmpty }.joined(separator: "\n")]
            switch field.kind {
            case .choice(let choices):
                card["method"] = "select"
                card["options"] = choices.map { $0.label }
            case .flag:
                card["method"] = "select"
                card["options"] = ["Yes", "No"]
            case .list(let choices, let minimum, let maximum):
                card["method"] = "select"
                card["options"] = choices.map { $0.label }
                var bounds = CodexFrame()
                bounds["minimum"] = minimum
                bounds["maximum"] = maximum
                card["multiple"] = bounds
            case .text: card["placeholder"] = field.required ? "Enter a value" : "Optional"
            case .number, .integer: card["placeholder"] = field.required ? "Enter a number" : "Optional number"
            }
            try show(question, card)
        case .later(let questions, let answers):
            guard answers.count < questions.count else {
                let said = zip(questions, answers).map { "\($0["title"] as? String ?? "")\n\($1)" }.joined(separator: "\n\n")
                return try sayAnswer(said)
            }
            let current = questions[answers.count]
            let options = KestrelAsk.offered(Self.options(current)).shown
            var card: CodexFrame = ["method": "input", "title": current["title"] as? String ?? "Codex"]
            if options.isEmpty {
                card["placeholder"] = "Enter an answer"
            } else {
                card["options"] = options
                card["placeholder"] = KestrelAsk.freeAnswer
            }
            try show(question, card)
        case .approval, .address: break
        }
    }

    private static func options(_ question: CodexFrame) -> [CodexFrame] {
        (question["options"] as? [String] ?? []).map { ["label": $0] }
    }

    /// The questions on a message Codex sent without waiting (`delivery: "async"`).
    func askLater(_ id: String, _ questions: [CodexFrame]) throws {
        // The host stops a helper that opens a card.
        guard !configuration.helper, !questions.isEmpty else { return }
        try next(CodexQuestion(request: id, cancellation: [:], kind: .later(questions: questions, answers: [])))
    }

    /// Their cards go once the person writes something else.
    func withdrawLaterQuestions() throws {
        for question in questions {
            guard case .later = question.kind else { continue }
            try host(["type": "extension_ui_withdraw", "id": question.dialog])
        }
        questions.removeAll { if case .later = $0.kind { true } else { false } }
    }

    private func show(_ question: CodexQuestion, _ card: CodexFrame) throws {
        var question = question
        question.dialog = UUID().uuidString.lowercased()
        questions.append(question)
        var frame = card
        frame["type"] = "extension_ui_request"
        frame["id"] = question.dialog
        // A card past the host's size limit cannot be answered.
        frame["title"] = Self.clip(card["title"] as? String ?? "Codex", Self.titleLimit)
        if let message = card["message"] as? String { frame["message"] = message.isEmpty ? nil : Self.clip(message, Self.messageLimit) }
        if let options = card["options"] as? [String] { frame["options"] = options.prefix(32).map { Self.clip($0, 512) } }
        try host(frame)
    }

    /// The person's answer. One for a card that is gone does nothing.
    func answer(_ frame: CodexFrame) throws {
        guard let id = frame["id"] as? String, let index = questions.firstIndex(where: { $0.dialog == id }) else { return }
        var question = questions.remove(at: index)
        let cancelled = frame["cancelled"] as? Bool == true
        let picks = cancelled ? nil : frame["values"] as? [String]
        // One pick of a list comes as a value, as any pick does.
        let value = cancelled ? nil : frame["value"] as? String ?? picks?.first
        switch question.kind {
        case .approval(let allow, let reject):
            try reply(question.request, value == "Allow once" ? allow : reject)
        case .address:
            let action = value == nil ? "cancel" : value == "I opened it" ? "accept" : "decline"
            try reply(question.request, ["action": action, "content": NSNull(), "_meta": NSNull()])
        case .input(let asked, var answers):
            guard let value, let current = asked.first(where: { answers[$0["id"] as? String ?? ""] == nil }),
                  let key = current["id"] as? String else { return try reply(question.request, question.cancellation) }
            let (options, labels) = KestrelAsk.offered(current["options"] as? [CodexFrame] ?? [])
            answers[key] = ["answers": [options.firstIndex(of: value).map { labels[$0] } ?? value]]
            question.kind = .input(questions: asked, answers: answers)
            try next(question)
        case .form(let server, let message, let fields, var values):
            guard let value else { return try reply(question.request, question.cancellation) }
            guard let field = fields.first(where: { values[$0.name] == nil }) else {
                let action = value == "Accept" ? "accept" : "decline"
                return try reply(question.request, ["action": action, "content": CodexFrame(), "_meta": NSNull()])
            }
            let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
            // NSNull marks a field left out; a value that does not parse is asked again.
            if text.isEmpty, !field.required {
                values[field.name] = NSNull()
            } else {
                switch field.kind {
                case .text: values[field.name] = value
                case .number:
                    if let number = Double(text), number.isFinite { values[field.name] = number }
                case .integer:
                    if let number = Int(text) { values[field.name] = number }
                case .flag: values[field.name] = value == "Yes"
                case .choice(let choices):
                    if let choice = choices.first(where: { $0.label == value }) { values[field.name] = choice.value }
                case .list(let choices, let minimum, let maximum):
                    let labels = picks ?? [value]
                    let chosen = labels.compactMap { label in choices.first { $0.label == label }?.value }
                    if chosen.count == labels.count,
                       NativeQuestionSelection(minimum: minimum, maximum: maximum).takes(chosen.count) { values[field.name] = chosen }
                }
            }
            question.kind = .form(server: server, message: message, fields: fields, values: values)
            try next(question)
        case .later(let asked, var answers):
            guard let value else { return }
            let (options, labels) = KestrelAsk.offered(Self.options(asked[answers.count]))
            answers.append(options.firstIndex(of: value).map { labels[$0] } ?? value)
            question.kind = .later(questions: asked, answers: answers)
            try next(question)
        }
    }

    /// Codex settled a question without us: its card goes.
    func resolved(_ request: Any) throws {
        let key = CodexQuestion.key(request)
        for question in questions where question.key == key { try host(["type": "extension_ui_withdraw", "id": question.dialog]) }
        questions.removeAll { $0.key == key }
    }

    /// Stop, the end of a turn, a new session: every card goes, and Codex hears that nobody answered.
    /// A turn's end leaves the questions Codex waits on nothing for.
    func withdrawQuestions(turnOnly: Bool = false) throws {
        if !turnOnly { try withdrawLaterQuestions() }
        let open = questions.filter { if case .later = $0.kind { false } else { true } }
        questions.removeAll { if case .later = $0.kind { false } else { true } }
        for question in open {
            // Codex may be gone already, which must not stop the turn from ending.
            try? reply(question.request, question.cancellation)
            try host(["type": "extension_ui_withdraw", "id": question.dialog])
        }
    }

    private func reply(_ id: Any, _ result: CodexFrame) throws {
        try server(["id": id, "result": result])
    }

    /// Anything else Codex asks is refused, and the thread says so: nothing is approved by silence.
    private func unsupported(_ method: String, id: Any, say: Bool = true) throws {
        try server(["id": id, "error": ["code": -32601, "message": "Method not found"] as CodexFrame])
        if say, ready { try notice("Codex asked for something Shepherd can't do (\(Self.clip(method, 80))), so it was refused.") }
    }

    static func clip(_ text: String, _ limit: Int) -> String {
        text.count > limit ? String(text.prefix(limit)) + "…" : text
    }

    private static func json(_ value: CodexFrame) -> String {
        let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
        return data.map { String(decoding: $0, as: UTF8.self) } ?? ""
    }
}
