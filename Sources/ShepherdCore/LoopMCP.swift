import Foundation

// A Goal loop reads and acts on outside services through MCP, whatever the service: the host calls
// a named tool of one of the loop's servers for a metric or to poll for new items (no model), and
// its step threads use the same servers, scoped to the ones it names, with writes held to the steps
// after Pick. Nothing here knows a service: a server is a name, a tool a name and JSON arguments.

/// One call to a tool of one of the loop's MCP servers, made by the host through pi's MCP runtime
/// with the configuration and sign-ins threads use.
public struct LoopMCPCall: Codable, Hashable, Sendable {
    /// Placeholders a polling source's arguments may hold, replaced at each poll: when the previous
    /// poll began (less `LoopMCPSource.overlap`), as ISO 8601 and as seconds since 1970.
    public static let sincePlaceholder = "{{since}}"
    public static let sinceUnixPlaceholder = "{{sinceUnix}}"

    public var server: String
    public var tool: String
    /// The tool's arguments: a JSON object, as text.
    public var arguments: String

    public init(server: String, tool: String, arguments: String = "{}") {
        self.server = server
        self.tool = tool
        self.arguments = arguments
    }

    private enum CodingKeys: String, CodingKey { case server, tool, arguments }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        server = try c.decodeIfPresent(String.self, forKey: .server) ?? ""
        tool = try c.decodeIfPresent(String.self, forKey: .tool) ?? ""
        arguments = try c.decodeIfPresent(String.self, forKey: .arguments) ?? "{}"
    }

    /// The arguments with the placeholders filled, as a JSON object; nil when they aren't one.
    public func arguments(since: Date) -> [String: Any]? {
        let text = arguments
            .replacingOccurrences(of: Self.sinceUnixPlaceholder, with: String(Int(since.timeIntervalSince1970)))
            .replacingOccurrences(of: Self.sincePlaceholder, with: ISO8601DateFormatter().string(from: since))
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [:] }
        return (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [String: Any]
    }

    public var validationError: String? {
        let server = server.trimmingCharacters(in: .whitespacesAndNewlines)
        if server.isEmpty { return "Name the MCP server to call." }
        if tool.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Name the \(server) tool to call." }
        if arguments(since: Date(timeIntervalSince1970: 0)) == nil { return "The \(tool) arguments must be a JSON object." }
        return nil
    }

    /// pi's MCP treats `-` and `_` in a server's name as one.
    public static func normalized(_ server: String) -> String {
        server.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "-", with: "_")
    }
}

/// An MCP tool the host polls for new items (a search or list since the last poll): each item
/// whose `id` it hasn't seen lands in the loop's inbox as a fenced signal, and with the signal
/// trigger on (`LoopSpec.onSignal`) new items start a cycle whose Suggest triages them.
public struct LoopMCPSource: Codable, Hashable, Sendable {
    public static let minimumInterval = 60
    public static let defaultInterval = 300
    /// How far before the previous poll `{{since}}` reaches, for items a service indexes late; the
    /// ids already seen drop the repeats.
    public static let overlap: TimeInterval = 10 * 60

    public var call: LoopMCPCall
    /// Where the items are in the tool's JSON result, a dot path ("messages", "data.issues"); nil
    /// takes the result itself when it is a list, else its first list.
    public var items: String?
    /// The dot path in an item to the value that names it for good ("id", "ts", "issue.key").
    public var id: String
    public var intervalSeconds: Int

    public init(call: LoopMCPCall, items: String? = nil, id: String = "id", intervalSeconds: Int = LoopMCPSource.defaultInterval) {
        self.call = call
        self.items = items
        self.id = id
        self.intervalSeconds = intervalSeconds
    }

    private enum CodingKeys: String, CodingKey { case call, items, id, intervalSeconds }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        call = try c.decode(LoopMCPCall.self, forKey: .call)
        items = try c.decodeIfPresent(String.self, forKey: .items)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? "id"
        intervalSeconds = try c.decodeIfPresent(Int.self, forKey: .intervalSeconds) ?? Self.defaultInterval
    }

    public var validationError: String? {
        if let problem = call.validationError { return problem }
        if id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Name the field that identifies each \(call.tool) item." }
        if intervalSeconds < Self.minimumInterval { return "Poll \(call.server) at most once a minute." }
        return nil
    }

    /// What the source's cursor belongs to: a changed call, path or id starts it over.
    public var fingerprint: String {
        [LoopMCPCall.normalized(call.server), call.tool, call.arguments, items ?? "", id].joined(separator: "\u{1F}")
    }
}

/// Where one MCP source of a loop stands, for the loop's page (`AutomationTriggerStatus.sources`).
public struct LoopSourceStatus: Codable, Hashable, Sendable {
    public var server: String
    public var tool: String
    /// The last poll that answered (seconds since 1970); nil before the first.
    public var lastPolledAt: Double?
    public var nextPollAt: Double?
    /// Items it has seen (and won't signal again), at most `seenLimit`.
    public var seen: Int
    /// Failed polls in a row; three pause the loop.
    public var failures: Int
    /// Why the last poll failed.
    public var problem: String?

    public init(server: String, tool: String, lastPolledAt: Double? = nil, nextPollAt: Double? = nil, seen: Int = 0,
                failures: Int = 0, problem: String? = nil) {
        self.server = server
        self.tool = tool
        self.lastPolledAt = lastPolledAt
        self.nextPollAt = nextPollAt
        self.seen = seen
        self.failures = failures
        self.problem = problem
    }

    private enum CodingKeys: String, CodingKey { case server, tool, lastPolledAt, nextPollAt, seen, failures, problem }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        server = try c.decodeIfPresent(String.self, forKey: .server) ?? ""
        tool = try c.decodeIfPresent(String.self, forKey: .tool) ?? ""
        lastPolledAt = try c.decodeIfPresent(Double.self, forKey: .lastPolledAt)
        nextPollAt = try c.decodeIfPresent(Double.self, forKey: .nextPollAt)
        seen = try c.decodeIfPresent(Int.self, forKey: .seen) ?? 0
        failures = try c.decodeIfPresent(Int.self, forKey: .failures) ?? 0
        problem = try c.decodeIfPresent(String.self, forKey: .problem)
    }
}

// MARK: - Steps

/// A step's model and thinking level; nil fields take the loop's own.
public struct LoopStepModel: Codable, Hashable, Sendable {
    public var model: String?
    public var thinking: ThinkingLevel?

    public init(model: String? = nil, thinking: ThinkingLevel? = nil) {
        self.model = model
        self.thinking = thinking
    }

    private enum CodingKeys: String, CodingKey { case model, thinking }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        thinking = try? c.decodeIfPresent(ThinkingLevel.self, forKey: .thinking)
    }
}

/// A model per step over the loop's own: unset steps use the loop's model pin (or the host's default).
public struct LoopStepModels: Codable, Hashable, Sendable {
    public var suggest: LoopStepModel?
    public var solutions: LoopStepModel?
    public var build: LoopStepModel?
    public var reflect: LoopStepModel?

    public init(suggest: LoopStepModel? = nil, solutions: LoopStepModel? = nil, build: LoopStepModel? = nil, reflect: LoopStepModel? = nil) {
        self.suggest = suggest
        self.solutions = solutions
        self.build = build
        self.reflect = reflect
    }

    public subscript(step: LoopStep) -> LoopStepModel? {
        switch step {
        case .suggest: suggest
        case .solutions: solutions
        case .build: build
        case .reflect: reflect
        case .pick, .run: nil
        }
    }

    var validationError: String? {
        for model in [suggest, solutions, build, reflect].compactMap({ $0?.model }) where model.trimmingCharacters(in: .whitespaces).isEmpty {
            return "Pick a model for each step that overrides the loop's."
        }
        return nil
    }
}

/// The loop's write tools: the tools of its MCP servers that change things outside (post a reply,
/// close an issue), and the steps they may run in. By default every tool its server doesn't mark
/// read-only (MCP's `readOnlyHint`) is a write, and writes run only in Build and Reflect, which come
/// after Pick. Step threads refuse a write anywhere else; reads are always allowed.
public struct LoopWritePolicy: Codable, Hashable, Sendable {
    public static let defaultSteps: [LoopStep] = [.build, .reflect]

    /// The steps write tools may run in.
    public var steps: [LoopStep]
    /// The write tools, as `server/tool` patterns (`*` for any run of characters: `chat/post_*`).
    /// Empty: every tool its server doesn't mark read-only.
    public var tools: [String]

    public init(steps: [LoopStep] = LoopWritePolicy.defaultSteps, tools: [String] = []) {
        self.steps = steps
        self.tools = tools
    }

    private enum CodingKeys: String, CodingKey { case steps, tools }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        steps = (try? c.decodeIfPresent([LoopStep].self, forKey: .steps))?.filter { $0 != .run && $0 != .pick } ?? Self.defaultSteps
        tools = (try? c.decodeIfPresent([String].self, forKey: .tools)) ?? []
    }

    public var validationError: String? {
        if steps.contains(where: { $0 == .pick || $0 == .run }) { return "Writes run in Suggest, Solutions, Build or Reflect." }
        for pattern in tools {
            let parts = pattern.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
            if parts.count != 2 || parts[0].trimmingCharacters(in: .whitespaces).isEmpty || parts[1].trimmingCharacters(in: .whitespaces).isEmpty {
                return "Name each write tool as server/tool (\"chat/post_reply\", \"tracker/update_*\")."
            }
        }
        return nil
    }
}
