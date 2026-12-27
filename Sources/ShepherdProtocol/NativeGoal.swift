import Foundation

public enum NativeGoalState: String, Codable, Hashable, Sendable, CaseIterable {
    /// Goal is on with no task yet: the user's next message becomes the goal. Sent only to clients that
    /// list `RemoteProtocol.nativeGoalReadyCapability`; older ones cannot decode it.
    case ready
    case working, checking, met, paused, needsYou
}

/// One conversation's goal, projected from the pi extension's durable session entries.
public struct NativeGoal: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var revision: Int
    public var text: String
    public var state: NativeGoalState
    public var elapsedSeconds: Double
    public var tokensUsed: Int
    public var reason: String?
    public var evidence: String?
    public var summary: String?
    public var checkedBy: String?
    public var confirmationRequired: Bool?
    public var confirmedByUser: Bool?
    /// Epoch milliseconds at the start of the current active interval. No server clock ticks.
    public var runningSince: Double?
    public var checkCount: Int?
    /// Epoch milliseconds when this run's 24 hours end.
    public var deadline: Double?
    /// Epoch milliseconds when a resting goal wakes itself. A resting goal is still `working`, so older
    /// clients show it as Working.
    public var restingUntil: Double?
    /// What a resting goal waits for, one short line ("CI on #482").
    public var waitingFor: String?
    /// True on a harness that may never say what it spent: no count shows rather than 0.
    public var countMayBeMissing: Bool?

    public init(id: String, revision: Int = 1, text: String, state: NativeGoalState,
                elapsedSeconds: Double = 0, tokensUsed: Int = 0,
                reason: String? = nil, evidence: String? = nil, summary: String? = nil,
                checkedBy: String? = nil, confirmationRequired: Bool? = nil, confirmedByUser: Bool? = nil,
                runningSince: Double? = nil, checkCount: Int? = nil,
                deadline: Double? = nil, restingUntil: Double? = nil, waitingFor: String? = nil) {
        self.id = id
        self.revision = revision
        self.text = text
        self.state = state
        self.elapsedSeconds = elapsedSeconds
        self.tokensUsed = tokensUsed
        self.reason = reason
        self.evidence = evidence
        self.summary = summary
        self.checkedBy = checkedBy
        self.confirmationRequired = confirmationRequired
        self.confirmedByUser = confirmedByUser
        self.runningSince = runningSince
        self.checkCount = checkCount
        self.deadline = deadline
        self.restingUntil = restingUntil
        self.waitingFor = waitingFor
    }

    public var isResting: Bool { state == .working && restingUntil != nil }
    public var restingUntilDate: Date? { isResting ? restingUntil.map { Date(timeIntervalSince1970: $0 / 1000) } : nil }

    public var isActive: Bool { state == .working || state == .checking }
    public var clockStart: Date? {
        guard isActive, let runningSince else { return nil }
        return Date(timeIntervalSince1970: runningSince / 1000 - elapsedSeconds)
    }
    public var timeLabel: String { timeLabel(at: Date()) }
    public func elapsed(at date: Date) -> Double {
        elapsedSeconds + (isActive ? runningSince.map { max(0, date.timeIntervalSince1970 - $0 / 1000) } ?? 0 : 0)
    }
    public func timeLabel(at date: Date) -> String {
        let seconds = Int(min(max(elapsed(at: date), 0), Double(Int.max / 2)))
        if seconds >= 3600 { return "\(seconds / 3600)h \(seconds % 3600 / 60)m" }
        return "\(seconds / 60)m \(seconds % 60)s"
    }
    public var metaLabel: String {
        switch state {
        case .ready: "your next message becomes the goal"
        case .paused: tokenLabel.isEmpty ? "by you" : "by you · " + tokenLabel
        case .needsYou: shortLabel(reason?.lowercased()) ?? "waiting for your input"
        case .checking: shortLabel(reason) ?? "checking · commands unavailable"
        case .met: Self.line(tokenLabel, confirmedByUser == true ? "" : shortLabel(summary) ?? "")
        case .working: isResting ? (Self.noteLabel(waitingFor).map { "waiting for " + $0 } ?? tokenLabel) : tokenLabel
        }
    }

    /// The chip's words after Needs you: why, in a few words ("24h limit reached").
    public var chipNote: String {
        state == .needsYou ? (shortLabel(reason?.lowercased()) ?? "") : ""
    }

    /// The panel's note: what a resting goal waits for, why one needs you, or how a met one ended.
    public var panelNote: String {
        switch state {
        case .working: Self.noteLabel(waitingFor).map { "Waiting for " + $0 } ?? ""
        case .needsYou: metaLabel.prefix(1).uppercased() + metaLabel.dropFirst()
        case .met: shortLabel(summary) ?? ""
        case .paused: (reason?.hasPrefix("paused when") == true ? "Paused when Shepherd restarted." : "Paused by you.")
            + " Resume, or send a message, to carry on."
        case .ready, .checking: ""
        }
    }

    /// Time worked, tokens and what is left of the 24 hours: the chip's panel ("1h 06m worked · 412k tokens · 22h 31m left").
    public func detailLabel(at date: Date = Date()) -> String {
        guard state != .ready else { return "" }
        var parts = [timeLabel(at: date) + " worked"] + (tokenLabel.isEmpty ? [] : [tokenLabel])
        if isActive, let deadline {
            let left = Int(max(0, deadline / 1000 - date.timeIntervalSince1970)) / 60
            parts.append((left >= 60 ? "\(left / 60)h \(left % 60)m" : "\(left)m") + " left")
        }
        return parts.joined(separator: " · ")
    }

    /// One line, no markup, at most 60 characters: what the agent said it is waiting for.
    static func noteLabel(_ text: String?) -> String? {
        guard let line = text?.components(separatedBy: .newlines).first else { return nil }
        let clean = line.replacingOccurrences(of: #"[^\p{L}\p{N} ,.:;!?·/+#@()-]"#, with: " ", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return clean.isEmpty ? nil : String(clean.prefix(60))
    }
    /// Notifications never include the user condition, evaluator feedback, or tool quotes.
    public var notificationLabel: String {
        state == .met ? Self.line(tokenLabel, confirmedByUser == true ? "confirmed by you" : "goal met") : "The goal stopped and needs your input."
    }
    private var tokenLabel: String {
        tokensUsed == 0 && countMayBeMissing == true ? "" : "\(Self.compactTokens(tokensUsed)) tokens"
    }

    private static func line(_ parts: String...) -> String {
        parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// "812", "71k", "1.6M", "47M": thousands then millions, never "47049k".
    public static func compactTokens(_ tokens: Int) -> String {
        if tokens >= 1_000_000 {
            let text = String(format: "%.1f", Double(tokens) / 1_000_000)
            return (text.hasSuffix(".0") ? String(text.dropLast(2)) : text) + "M"
        }
        return tokens >= 1_000 ? "\(tokens / 1_000)k" : "\(tokens)"
    }

    private func shortLabel(_ text: String?) -> String? {
        guard let text else { return nil }
        let line = (text.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: .newlines).first ?? "")
            .replacingOccurrences(of: id, with: " ")
            .replacingOccurrences(of: #"\b(?:entryId|toolCallId|goalId)\s*[:=]?\s*\S+|\b[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\b|\b(?=[0-9a-f]*[a-f])(?=[0-9a-f]*\d)[0-9a-f]{8,}\b|\b[\w-]{24,}\b|"[^"\n]*"|`[^`\n]*`"#,
                                  with: " ", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"[^\p{L}\p{N} ,.:;!?·/+-]"#, with: " ", options: .regularExpression)
        var result = ""
        for word in line.split(whereSeparator: \.isWhitespace) {
            let next = result.isEmpty ? String(word) : result + " " + word
            guard next.utf16.count <= 40 else { break }
            result = next
        }
        return result.isEmpty ? nil : result
    }

    public var isValid: Bool {
        UUID(uuidString: id) != nil && revision >= 1 && (state == .ready || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            && text.utf16.count <= 32768 && elapsedSeconds.isFinite && elapsedSeconds >= 0 && tokensUsed >= 0
            && (reason?.utf16.count ?? 0) <= 4096 && (evidence?.utf16.count ?? 0) <= 8192
            && (summary?.utf16.count ?? 0) <= 40 && (checkedBy?.utf16.count ?? 0) <= 256
            && (checkedBy == nil || !checkedBy!.contains(where: { $0.isNewline || $0.isASCII && ($0.asciiValue! < 32 || $0.asciiValue! == 127) }))
            && (runningSince == nil || runningSince!.isFinite && runningSince! >= 0)
            && (checkCount == nil || checkCount! >= 0 && checkCount! <= 25)
            && (deadline == nil || deadline!.isFinite && deadline! >= 0)
            && (restingUntil == nil || restingUntil!.isFinite && restingUntil! >= 0)
            && (waitingFor?.utf16.count ?? 0) <= 256
            && (confirmationRequired != true || state == .needsYou)
            && (confirmedByUser != true || state == .met)
    }

    /// Only the dedicated widget is decoded. Other machine widgets remain invisible.
    public static func readWidget(_ text: String) -> NativeGoal? {
        let prefix = "SHEPHERD_GOAL:"
        guard text.hasPrefix(prefix), text.utf8.count <= 256 * 1024,
              let goal = try? JSONDecoder().decode(Self.self, from: Data(text.dropFirst(prefix.count).utf8)), goal.isValid else { return nil }
        return goal
    }
}

public enum NativeGoalAction: Codable, Hashable, Sendable {
    case set(text: String)
    case pause, resume, clear, confirm
    case edit(text: String)

    public var isValid: Bool {
        switch self {
        case .set(let text), .edit(let text): validText(text)
        default: true
        }
    }
    private func validText(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.utf16.count <= 32768
    }

    /// Internal extension commands are typed controls, never instructions to the working model.
    public var command: String {
        var object: [String: Any]
        switch self {
        case .set(let text): object = ["action": "set", "text": text]
        case .edit(let text): object = ["action": "edit", "text": text]
        case .pause: object = ["action": "pause"]
        case .resume: object = ["action": "resume"]
        case .clear: object = ["action": "clear"]
        case .confirm: object = ["action": "confirm"]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return "" }
        return "/shepherd-goal " + json
    }
}
