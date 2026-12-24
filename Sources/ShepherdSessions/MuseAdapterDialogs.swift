import Foundation

extension MuseBridge {
    /// What Muse Code takes of an answer in the person's own words.
    private static let answerLimit = 500
    private static let answerFollows = "My answer is too long for this field. It is in full in my next message."

    /// Tools go by the names every harness gives them, so the thread shows each as itself: Muse Code's own question tool by
    /// ask_user's, and Shepherd's without their server's.
    static func toolName(_ item: MuseFrame) -> String? {
        (item["tool"] as? String).map { MuseCall.name($0, decodedArguments(item)) }
    }

    static func decodedArguments(_ item: MuseFrame) -> MuseFrame {
        let raw = item["args"] as? String ?? "{}"
        return (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? MuseFrame ?? ["input": raw]
    }

    /// The same question arrives as a notification and a server request. Issue a distinct
    /// dialog id for each stage, so an old answer can never authorize a new requirement.
    func present(_ params: MuseFrame) throws {
        guard let key = (params["approvalId"] ?? params["userInputId"]) as? String, !settledDialogs.contains(key) else { return }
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
            let card = MuseApprovalCard(try asRun(question), cwd: configuration.cwd)
            question["dialog"] = id
            question["allow"] = card.rejectOnly ? nil : allow?["choiceId"]
            question["deny"] = reject
            dialogs[key] = question
            let choices = question["allow"] == nil ? ["Reject"] : ["Reject", "Allow once"]
            try host(["type": "extension_ui_request", "id": id, "method": "select", "title": card.title,
                      "message": card.message, "options": choices])
        } else if let questions = params["questions"] as? [MuseFrame], !questions.isEmpty {
            try nextQuestion(key, question: question, answers: [])
        }
    }

    /// Muse Code keeps the model's arguments on an approval after a hook changed them: the card is of what the hook gave back.
    private func asRun(_ params: MuseFrame) throws -> MuseFrame {
        guard let input = (params["toolCallId"] as? String).flatMap({ rewritten[$0] }) else { return params }
        var params = params
        let data = try JSONSerialization.data(withJSONObject: input, options: [.sortedKeys, .withoutEscapingSlashes])
        params["rawArgs"] = String(decoding: data, as: UTF8.self)
        return params
    }

    private func nextQuestion(_ key: String, question: MuseFrame, answers: [MuseFrame]) throws {
        guard let questions = question["questions"] as? [MuseFrame] else { return }
        if answers.count == questions.count {
            try submitAnswers(key, question: question, answers: answers)
            return
        }
        var question = question
        let current = questions[answers.count], id = UUID().uuidString
        let (options, labels) = KestrelAsk.offered(current["options"] as? [MuseFrame] ?? [])
        let selection = current["selection"] as? MuseFrame
        question["dialog"] = id
        question["answers"] = answers
        dialogs[key] = question
        var frame: MuseFrame = ["type": "extension_ui_request", "id": id, "method": "input",
                                 "title": current["question"] as? String ?? "Muse Code"]
        if options.isEmpty {
            frame["message"] = labels.joined(separator: "\n")
            frame["placeholder"] = "Enter an answer"
        } else {
            // As ask_user offers its own: options over a field for the person's words, so both draw the same.
            frame["options"] = options
            frame["placeholder"] = KestrelAsk.freeAnswer
            if selection?["mode"] as? String == "multiple" {
                var bounds: MuseFrame = ["allowsText": true]
                bounds["minimum"] = selection?["minSelections"] as? Int
                bounds["maximum"] = selection?["maxSelections"] as? Int
                frame["multiple"] = bounds
            }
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
        let cancelled = frame["cancelled"] as? Bool == true
        let value = cancelled ? nil : frame["value"] as? String
        let values = cancelled ? nil : frame["values"] as? [String]
        if let requirement = question["currentRequirementId"] as? MuseFrame, let reject = question["deny"] as? String {
            let selected = value == "Allow once" ? question["allow"] as? String ?? reject : reject
            try decide("approval/decide", ["approvalId": key, "requirementId": requirement, "choiceId": selected],
                       key: key, question: question)
        } else if value != nil || values != nil, var answers = question["answers"] as? [MuseFrame],
                  let questions = question["questions"] as? [MuseFrame], answers.count < questions.count {
            let current = questions[answers.count]
            let multiple = (current["selection"] as? MuseFrame)?["mode"] as? String == "multiple"
            let (options, labels) = KestrelAsk.offered(current["options"] as? [MuseFrame] ?? [])
            func label(_ shown: String) -> String? { options.firstIndex(of: shown).map { labels[$0] } }
            var answer: MuseFrame
            if multiple, let values {
                // Muse Code takes picks or words, and a note beside picks: words typed with picks are that note.
                answer = ["selectedLabels": values.compactMap(label)]
                if let value, !value.isEmpty { answer["note"] = value }
            } else if let value, let picked = label(value) {
                answer = multiple ? ["selectedLabels": [picked]] : ["selectedLabel": picked]
            } else {
                answer = ["freeText": value ?? ""]
            }
            answer["questionId"] = current["id"]
            answers.append(answer)
            try nextQuestion(key, question: question, answers: answers)
        } else {
            try decide("userInput/cancel", ["userInputId": key], key: key, question: question)
        }
    }

    /// An answer longer than the field goes first as a message, so the model has every word of it when it reads the answer.
    private func submitAnswers(_ key: String, question: MuseFrame, answers: [MuseFrame]) throws {
        var short = answers, long: [(question: String, answer: String)] = []
        for index in answers.indices {
            let field = answers[index]["note"] == nil ? "freeText" : "note"
            guard let text = answers[index][field] as? String, text.unicodeScalars.count > Self.answerLimit else { continue }
            let asked = (question["questions"] as? [MuseFrame])?[index]["question"] as? String ?? ""
            long.append((asked, text))
            short[index][field] = Self.answerFollows
        }
        let fields: MuseFrame = ["userInputId": key, "answers": short]
        guard !long.isEmpty else { return try decide("userInput/answer", fields, key: key, question: question) }
        let text = long.count == 1 ? long[0].answer : long.map { $0.question + "\n" + $0.answer }.joined(separator: "\n\n")
        try say(text) { bridge, sent in
            guard let pending = bridge.dialogs[key], pending["dialog"] == nil else { return }
            if sent { return try bridge.decide("userInput/answer", fields, key: key, question: question) }
            bridge.dialogs.removeValue(forKey: key)
            try bridge.present(question.filter { $0.key != "answers" })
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
