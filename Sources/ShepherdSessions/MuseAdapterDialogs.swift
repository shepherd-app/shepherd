import Foundation

extension MuseBridge {
    /// Tools go by the names every harness gives them, so the thread shows each as itself: Muse Code's own question tool by
    /// ask_user's, and Shepherd's without their server's.
    static func toolName(_ item: MuseFrame) -> String? {
        guard let name = item["tool"] as? String else { return nil }
        let server = "mcp__shepherd__"
        return name == "request_user_input" ? KestrelAsk.tool.name : name.hasPrefix(server) ? String(name.dropFirst(server.count)) : name
    }

    /// The same question arrives as a notification and a server request. Issue a distinct
    /// dialog id for each stage, so an old answer can never authorize a new requirement.
    func present(_ params: MuseFrame) throws {
        guard let key = (params["approvalId"] ?? params["userInputId"]) as? String else { return }
        let previous = dialogs[key]
        if let previous {
            if params["userInputId"] != nil { return }
            if let prior = previous["currentRequirementId"] as? NSDictionary,
               prior.isEqual(params["currentRequirementId"]) { return }
        }
        var question = previous ?? [:]
        question.merge(params) { _, new in new }
        if let choices = params["availableChoices"] as? [MuseFrame] {
            // No durable policy amendments or implicit grants. Show only the exact operation
            // the user can allow once, with the server's rejection as the safe default.
            guard params["currentRequirementId"] is MuseFrame, !choices.isEmpty else { return }
            let allow = choices.first { $0["scope"] as? String == "once" && $0["decision"] as? String == "approved" }
            let deny = choices.first { $0["decision"] as? String == "denied" } ?? choices.first { $0["decision"] as? String == "abort" }
            guard let reject = deny?["choiceId"] as? String else { throw MuseFailure("Unsupported Muse Code approval.") }
            let id = UUID().uuidString
            question["dialog"] = id
            question["allow"] = allow?["choiceId"]
            question["deny"] = reject
            dialogs[key] = question
            let tool = question["toolName"] as? String ?? "tool"
            let raw = question["rawArgs"] as? String ?? ""
            let subject = try JSONSerialization.data(withJSONObject: question["subject"] as? MuseFrame ?? [:], options: [.sortedKeys, .withoutEscapingSlashes])
            let detail = String(decoding: subject, as: UTF8.self) + "\n" + raw
            let choices = allow == nil ? ["Reject"] : ["Reject", "Allow once"]
            try host(["type": "extension_ui_request", "id": id, "method": "select", "title": "Muse Code: \(tool)",
                      "message": detail, "options": choices])
        } else if let questions = params["questions"] as? [MuseFrame], !questions.isEmpty {
            try nextQuestion(key, question: question, answers: [])
        }
    }

    private func nextQuestion(_ key: String, question: MuseFrame, answers: [MuseFrame]) throws {
        guard let questions = question["questions"] as? [MuseFrame] else { return }
        if answers.count == questions.count {
            try decide("userInput/answer", ["userInputId": key, "answers": answers], key: key, question: question)
            return
        }
        var question = question
        let current = questions[answers.count], id = UUID().uuidString
        let (options, labels) = KestrelAsk.offered(current["options"] as? [MuseFrame] ?? [])
        let multiple = (current["selection"] as? MuseFrame)?["mode"] as? String == "multiple"
        question["dialog"] = id
        question["answers"] = answers
        dialogs[key] = question
        var frame: MuseFrame = ["type": "extension_ui_request", "id": id, "method": "input",
                                 "title": current["question"] as? String ?? "Muse Code"]
        if multiple || options.isEmpty {
            frame["message"] = labels.joined(separator: "\n")
            frame["placeholder"] = "Enter an answer"
        } else {
            // As ask_user offers its own: options over a field for the person's words, so both draw the same.
            frame["options"] = options
            frame["placeholder"] = KestrelAsk.freeAnswer
        }
        try host(frame)
        try engage(key)
    }

    /// Muse Code gives a question up after 5 minutes, or the 1 to 4 minutes a question the model asked for, and each sign that
    /// someone is at it starts the wait again (`userInput/engaged`). While the card is up it waits, as Pi's does; nothing
    /// is answered.
    private func engage(_ key: String, now: Date = Date()) throws {
        dialogs[key]?["engageAt"] = now.addingTimeInterval(Self.engageInterval)
        var params: MuseFrame = ["userInputId": key]
        params["sessionId"] = history.nativeID
        try server(["jsonrpc": "2.0", "method": "userInput/engaged", "params": params])
    }

    static let engageInterval: TimeInterval = 30

    /// The questions on a card now.
    private var shownQuestions: [(key: String, value: MuseFrame)] {
        dialogs.filter { $0.value["dialog"] != nil && $0.value["engageAt"] != nil }
    }

    var engageDeadline: Date? { shownQuestions.compactMap { $0.value["engageAt"] as? Date }.min() }

    func engageDue(now: Date) throws {
        for (key, question) in shownQuestions where (question["engageAt"] as? Date ?? now) <= now {
            try engage(key, now: now)
        }
    }

    /// Muse Code is done with it: its card goes, and the thread says so if nobody had answered in time.
    func settled(_ key: String, timedOut: String?) throws {
        guard let id = dialogs.removeValue(forKey: key)?["dialog"] as? String else { return }
        try host(["type": "extension_ui_withdraw", "id": id])
        guard let timedOut else { return }
        try finish(["role": "custom", "customType": "shepherd.muse.timeout", "context": false, "display": true,
                    "content": "\(timedOut) timed out before it was answered.", "timestamp": Date().timeIntervalSince1970 * 1000])
    }

    func answer(_ frame: MuseFrame) throws {
        guard let id = frame["id"] as? String, let (key, question) = dialogs.first(where: { $0.value["dialog"] as? String == id }) else { return }
        dialogs[key]?["dialog"] = nil
        let value = frame["cancelled"] as? Bool == true ? nil : frame["value"] as? String
        if let requirement = question["currentRequirementId"] as? MuseFrame, let reject = question["deny"] as? String {
            let selected = value == "Allow once" ? question["allow"] as? String ?? reject : reject
            try decide("approval/decide", ["approvalId": key, "requirementId": requirement, "choiceId": selected],
                       key: key, question: question)
        } else if let value, var answers = question["answers"] as? [MuseFrame],
                  let questions = question["questions"] as? [MuseFrame], answers.count < questions.count {
            let current = questions[answers.count]
            let multiple = (current["selection"] as? MuseFrame)?["mode"] as? String == "multiple"
            let (options, labels) = KestrelAsk.offered(current["options"] as? [MuseFrame] ?? [])
            let label = multiple ? nil : options.firstIndex(of: value).map { labels[$0] }
            var answer: MuseFrame = label.map { ["selectedLabel": $0] } ?? ["freeText": value]
            answer["questionId"] = current["id"]
            answers.append(answer)
            try nextQuestion(key, question: question, answers: answers)
        } else {
            try decide("userInput/cancel", ["userInputId": key], key: key, question: question)
        }
    }

    private func decide(_ method: String, _ fields: MuseFrame, key: String, question: MuseFrame) throws {
        try command(method, fields) { bridge, _, error in
            guard error != nil, let pending = bridge.dialogs[key], pending["dialog"] == nil else { return }
            bridge.dialogs.removeValue(forKey: key)
            try bridge.present(question)
        }
    }
}
