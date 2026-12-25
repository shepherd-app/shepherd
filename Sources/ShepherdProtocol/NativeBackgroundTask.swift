import Foundation

/// One piece of work an agent left running in the background (a build, a test run), for the tray above the composer.
public struct NativeBackgroundTask: Codable, Hashable, Sendable, Identifiable {
    public enum State: String, Codable, Hashable, Sendable {
        case running, done, failed, stopped

        /// A state a newer host added reads as finished: only `running` offers Stop.
        public init(from decoder: Decoder) throws {
            self = State(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .done
        }
    }

    public static let titleLimit = 200
    public static let detailLimit = 300

    /// The harness's own id for the work, which Stop and the output name.
    public var id: String
    /// What the agent said it is for ("Build the iOS app").
    public var title: String
    /// The first line of its command; nil for work that isn't one.
    public var detail: String?
    public var state: State
    /// Milliseconds since epoch, on the host's clock.
    public var startedAt: Double
    public var endedAt: Double?
    /// Whether the host can read what it printed (`NativeThreadRequest.backgroundOutput`).
    public var hasOutput: Bool

    public init(id: String, title: String, detail: String? = nil, state: State = .running, startedAt: Double, endedAt: Double? = nil,
                hasOutput: Bool = false) {
        self.id = id
        self.title = String(title.prefix(Self.titleLimit))
        self.detail = detail.map { String($0.prefix(Self.detailLimit)) }
        self.state = state
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.hasOutput = hasOutput
    }

    private enum CodingKeys: String, CodingKey { case id, title, detail, state, startedAt, endedAt, hasOutput }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try values.decode(String.self, forKey: .id), title: try values.decode(String.self, forKey: .title),
                  detail: try values.decodeIfPresent(String.self, forKey: .detail),
                  state: try values.decodeIfPresent(State.self, forKey: .state) ?? .running,
                  startedAt: try values.decode(Double.self, forKey: .startedAt),
                  endedAt: try values.decodeIfPresent(Double.self, forKey: .endedAt),
                  hasOutput: try values.decodeIfPresent(Bool.self, forKey: .hasOutput) ?? false)
    }
}

/// The end of what a background task has printed.
public struct NativeBackgroundOutput: Codable, Hashable, Sendable {
    public var taskID: String
    public var text: String
    /// Earlier output was left out.
    public var clipped: Bool

    public init(taskID: String, text: String, clipped: Bool = false) {
        self.taskID = taskID
        self.text = text
        self.clipped = clipped
    }
}

/// A task as a harness's adapter reports it: `outputFile` is where it prints on this Mac, and never leaves the host.
public struct RPCBackgroundTask: Codable, Hashable, Sendable {
    public var task: NativeBackgroundTask
    public var outputFile: String?

    public init(task: NativeBackgroundTask, outputFile: String? = nil) {
        self.task = task
        self.outputFile = outputFile
        self.task.hasOutput = outputFile != nil
    }

    private enum CodingKeys: String, CodingKey { case outputFile }

    public init(from decoder: Decoder) throws {
        self.init(task: try NativeBackgroundTask(from: decoder),
                  outputFile: try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent(String.self, forKey: .outputFile))
    }

    public func encode(to encoder: Encoder) throws {
        try task.encode(to: encoder)
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encodeIfPresent(outputFile, forKey: .outputFile)
    }
}

/// How Claude Code answers a command that goes on in the background: the call is over at once, the work isn't. Its words
/// differ with why it went there (asked for, timed out, sent there by a person); the file it names after the task doesn't.
public enum BackgroundLaunch {
    private static let marker = "Output is being written to: "

    /// "Command running in background with ID: b1. Output is being written to: /tmp/…/tasks/b1.output. You will be …"
    public static func parse(_ text: String) -> (id: String, outputFile: String)? {
        guard text.hasPrefix("Command "), let start = text.range(of: marker) else { return nil }
        let rest = text[start.upperBound...]
        guard rest.first == "/", let end = rest.range(of: ".output"),
              !rest[..<end.lowerBound].contains(where: \.isNewline),
              let slash = rest[..<end.lowerBound].lastIndex(of: "/") else { return nil }
        let id = rest[rest.index(after: slash)..<end.lowerBound]
        guard !id.isEmpty, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }),
              rest[..<slash].hasSuffix("/tasks") else { return nil }
        return (String(id), String(rest[..<end.upperBound]))
    }
}
