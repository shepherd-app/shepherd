import Foundation

// Wire types for `pi --mode rpc` (pi's docs/rpc.md). Decoding is lenient by
// design: unknown fields are ignored, unknown event types become
// `.unknown(type:)`, and free-form payloads (`data`, `args`) are kept as
// `JSONValue` so callers decode what they need; `get_messages` alone decodes
// its history typed, falling back to JSON when it does not fit. pi's formats
// are not a contract we control.

/// An arbitrary JSON document.
public enum JSONValue: Codable, Hashable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        // Most values are strings and objects: try those first, since every failed attempt
        // builds a DecodingError. Bool stays ahead of Double so true and false are never numbers.
        if c.decodeNil() {
            self = .null
        } else if let s = try? c.decode(String.self) {
            self = .string(s)
        } else if let o = try? c.decode([String: JSONValue].self) {
            self = .object(o)
        } else if let b = try? c.decode(Bool.self) {
            self = .bool(b)
        } else if let n = try? c.decode(Double.self) {
            self = .number(n)
        } else if let a = try? c.decode([JSONValue].self) {
            self = .array(a)
        } else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let n): try c.encode(n)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    public subscript(key: String) -> JSONValue? {
        if case .object(let o) = self { return o[key] }
        return nil
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var doubleValue: Double? {
        if case .number(let n) = self { return n }
        return nil
    }

    /// A count (tokens, a context window) as `Int(reportedCount:)` reads it.
    public var countValue: Int? {
        doubleValue.flatMap(Int.init(reportedCount:))
    }

    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let a) = self { return a }
        return nil
    }

    /// Re-decode this value as a concrete type.
    public func decode<T: Decodable>(_ type: T.Type) throws -> T {
        try JSONDecoder().decode(type, from: JSONEncoder().encode(self))
    }
}

extension Int {
    /// A count pi reported as a JSON number, truncated toward zero. `Int(_: Double)` traps at
    /// 2^63 and beyond, and pi passes a models.json `contextWindow` through as written (1e20 for
    /// "unlimited"), so anything that large is `Int.max`. NaN, infinities, and negatives are nil.
    public init?(reportedCount value: Double) {
        guard value.isFinite, value >= 0 else { return nil }
        self = value >= Double(Int.max) ? .max : Int(value)
    }
}

// MARK: - Commands (stdin)

public struct RPCImage: Codable, Hashable, Sendable {
    public var data: String
    public var mimeType: String

    public init(data: String, mimeType: String) {
        self.data = data
        self.mimeType = mimeType
    }

    enum CodingKeys: String, CodingKey { case type, data, mimeType }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        data = try c.decode(String.self, forKey: .data)
        mimeType = try c.decode(String.self, forKey: .mimeType)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode("image", forKey: .type)
        try c.encode(data, forKey: .data)
        try c.encode(mimeType, forKey: .mimeType)
    }
}

public enum RPCStreamingBehavior: String, Codable, Hashable, Sendable { case steer, followUp }

/// When a host message joins a run in flight (`RPCCommand.customMessage`).
public enum RPCHostMessageDelivery: String, Codable, Hashable, Sendable { case steer, context, followUp }

/// A tool the host serves a harness itself (`register_tools`): the harness asks for each call with `tool_request`
/// and waits for `tool_response`. `parameters` is the tool's JSON Schema.
public struct RPCHostTool: Encodable, Hashable, Sendable {
    public var name: String
    public var description: String
    public var parameters: JSONValue
    /// Kestrel: a Codemode script may call it too (`tools.<name>(…)`); absent for none.
    public var codemode: Bool?
    /// Explicit scheduling hint from the registering host, not a grant of access. Absent means serialize in scripts.
    public var parallelRead: Bool?

    public init(name: String, description: String, parameters: JSONValue, codemode: Bool? = nil, parallelRead: Bool? = nil) {
        self.name = name
        self.description = description
        self.parameters = parameters
        self.codemode = codemode
        self.parallelRead = parallelRead
    }
}

/// One block of a host tool's answer, as MCP carries it: words, or a picture as base64.
public enum RPCToolResponseBlock: Hashable, Sendable {
    case text(String)
    case image(data: String, mimeType: String)
}

/// What Shepherd sends pi. None of it names a session file (`switch_session`, `fork`,
/// `export_html`): a path is where pi writes, and Shepherd's pi writes only inside its own pi home
/// (`PiHome`). A command that ever needs one checks it with `PiHome.contains` first.
public enum RPCCommand: Encodable, Hashable, Sendable {
    case prompt(message: String, images: [RPCImage] = [], streamingBehavior: RPCStreamingBehavior? = nil, workerReport: Bool = false)
    case abort
    /// Cancels the automatic retry pi is waiting to make; the failed turn ends as it failed.
    case abortRetry
    /// Empties pi's steering and follow-up queues and answers with their text.
    case clearQueue
    case getState
    case setSessionName(String)
    /// The saved history, with each image named by `RPCImageRef` instead of carrying its bytes (Shepherd's pinned engine).
    case getMessages
    /// `getMessages` one page at a time: the saved history after the entry `after` names (from the start when nil), up to
    /// about `maxBytes`. The answer's `nextPage` names where the next page starts; nil on the last (Shepherd's pinned engine).
    case getMessagesPage(after: String?, maxBytes: Int)
    /// One saved image's bytes, by the SHA-256 `getMessages` named it with (Shepherd's pinned engine).
    case getImage(sha256: String)
    case recoverCheckpoint(token: String, operationID: UUID)
    case getRestartRecovery
    case resumeSession(token: String, operationID: UUID)
    case getRecoveryOperation(operationID: UUID)
    case getSessionStats
    case getCommands
    /// Shepherd's pinned engine: skills-only disk refresh, refused while busy.
    case refreshSkills
    case setModel(provider: String, modelId: String)
    case setThinkingLevel(level: String)
    /// A harness that keeps the speed itself (Kestrel): `standard` or `fast`, from its next model call. pi reads a file instead.
    case setServiceTier(tier: String)
    /// The levels the session's current model takes (`{"levels": [...]}`).
    case getAvailableThinkingLevels
    case newSession
    /// `values`: the picks of a harness's question that takes several; `value` then holds the person's words.
    case extensionUIResponse(id: String, value: String? = nil, confirmed: Bool? = nil, cancelled: Bool? = nil, values: [String]? = nil)
    /// Summarize the conversation now, keeping what `customInstructions` asks for. pi answers
    /// once the summary is written, with its result. (Never `set_auto_compaction`: pi writes
    /// that to the user's settings.json.)
    case compact(customInstructions: String? = nil)
    /// Tools the host serves (`RPCHostTool`), offered from the next model request.
    case registerTools([RPCHostTool])
    /// The host's answer to one `tool_request`. Words alone go as a string, which every harness reads; with a picture
    /// the answer goes as blocks (`{"type":"text","text"}`, `{"type":"image","data","mimeType"}`).
    case toolResponse(id: String, content: [RPCToolResponseBlock], isError: Bool)
    /// A host message (Kestrel's `custom_message`; what pi's extensions say with `sendMessage`): `content` of the host's own
    /// `customType`, which the model reads as the user's and the thread shows only when `display`. On an idle thread it joins
    /// now, or with `triggerTurn` starts a run. While a run is in flight it waits as `deliverAs` says: `steer` (the harness's
    /// default) joins with steering and gets a reply; `context` joins after the run's next tool batch or as it ends and never
    /// asks for a turn (another thread's report); `followUp` joins once the run settles, in a run of its own with
    /// `triggerTurn` (a helper's notice). It comes back as a `custom` message.
    case customMessage(content: String, customType: String, display: Bool = false, details: JSONValue? = nil,
                       triggerTurn: Bool = false, deliverAs: RPCHostMessageDelivery? = nil)
    /// A harness that takes the host's own words for its system prompt (Kestrel): what the host adds, for the runs that start
    /// after it. Each `section` (one unnamed when nil) replaces only itself, so a Project's live context and a thread's goal
    /// never overwrite each other. pi's extensions add theirs themselves.
    case setInstructions(text: String, section: String? = nil)
    /// A command of Kestrel's own host protocol, with its fields as they go: its gates (`set_tool_gate`,
    /// `set_settle_gate`, `set_input_gate`) and their answers, a host message with every field (`custom_message`), a one-off
    /// reply (`complete`). pi takes none of them.
    case harness(type: String, fields: [String: JSONValue])
    /// A harness that serves it (Kestrel): while `enabled`, a run holds before its next model request at a boundary any
    /// harness can continue from and says so (`RPCEvent.boundaryHeld`); off lets it go on. How a thread changes harness
    /// mid-run. pi holds through its status extension instead (`parkForUpdate`).
    case holdAtBoundary(enabled: Bool)

    /// The wire `type` field.
    public var type: String {
        switch self {
        case .prompt: return "prompt"
        case .abort: return "abort"
        case .abortRetry: return "abort_retry"
        case .clearQueue: return "clear_queue"
        case .getState: return "get_state"
        case .setSessionName: return "set_session_name"
        case .getMessages, .getMessagesPage: return "get_messages"
        case .getImage: return "get_image"
        case .getRestartRecovery: return "get_restart_recovery"
        case .resumeSession: return "resume_session"
        case .recoverCheckpoint: return "recover_checkpoint"
        case .getRecoveryOperation: return "get_recovery_operation"
        case .getSessionStats: return "get_session_stats"
        case .getCommands: return "get_commands"
        case .refreshSkills: return "refresh_skills"
        case .setModel: return "set_model"
        case .setThinkingLevel: return "set_thinking_level"
        case .setServiceTier: return "set_service_tier"
        case .getAvailableThinkingLevels: return "get_available_thinking_levels"
        case .newSession: return "new_session"
        case .extensionUIResponse: return "extension_ui_response"
        case .compact: return "compact"
        case .registerTools: return "register_tools"
        case .toolResponse: return "tool_response"
        case .customMessage: return "custom_message"
        case .setInstructions: return "set_instructions"
        case .harness(let type, _): return type
        case .holdAtBoundary: return "hold_at_boundary"
        }
    }

    enum CodingKeys: String, CodingKey {
        case type, message, images, streamingBehavior, provider, modelId, level, tier, id, value, values, confirmed, cancelled, customInstructions, history, token, operationID, sha256, name, after, maxBytes, tools, content, isError, customType, details, display, text
        case triggerTurn, deliverAs, section, enabled, workerReport
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(type, forKey: .type)
        switch self {
        case .prompt(let message, let images, let streamingBehavior, let workerReport):
            if workerReport { try c.encode(true, forKey: .workerReport) }
            try c.encode(message, forKey: .message)
            if !images.isEmpty { try c.encode(images, forKey: .images) }
            try c.encodeIfPresent(streamingBehavior, forKey: .streamingBehavior)
        case .setSessionName(let name):
            try c.encode(name, forKey: .name)
        case .setModel(let provider, let modelId):
            try c.encode(provider, forKey: .provider)
            try c.encode(modelId, forKey: .modelId)
        case .setThinkingLevel(let level):
            try c.encode(level, forKey: .level)
        case .setServiceTier(let tier):
            try c.encode(tier, forKey: .tier)
        case .extensionUIResponse(let id, let value, let confirmed, let cancelled, let values):
            try c.encodeIfPresent(values, forKey: .values)
            try c.encode(id, forKey: .id)
            try c.encodeIfPresent(value, forKey: .value)
            try c.encodeIfPresent(confirmed, forKey: .confirmed)
            try c.encodeIfPresent(cancelled, forKey: .cancelled)
        case .compact(let customInstructions):
            try c.encodeIfPresent(customInstructions, forKey: .customInstructions)
        case .getMessages:
            try c.encode(true, forKey: .history)
            try c.encode("refs", forKey: .images)
        case .getMessagesPage(let after, let maxBytes):
            try c.encode(true, forKey: .history)
            try c.encode("refs", forKey: .images)
            try c.encodeIfPresent(after, forKey: .after)
            try c.encode(maxBytes, forKey: .maxBytes)
        case .getImage(let sha256):
            try c.encode(sha256, forKey: .sha256)
        case .registerTools(let tools):
            try c.encode(tools, forKey: .tools)
        case .toolResponse(let id, let content, let isError):
            try c.encode(id, forKey: .id)
            let words = content.compactMap { if case .text(let text) = $0 { text } else { nil } }
            if words.count == content.count {
                try c.encode(words.joined(separator: "\n"), forKey: .content)
            } else {
                var blocks = c.nestedUnkeyedContainer(forKey: .content)
                for block in content {
                    switch block {
                    case .text(let text): try blocks.encode(["type": "text", "text": text])
                    case .image(let data, let mimeType): try blocks.encode(["type": "image", "data": data, "mimeType": mimeType])
                    }
                }
            }
            try c.encode(isError, forKey: .isError)
        case .customMessage(let content, let customType, let display, let details, let triggerTurn, let deliverAs):
            try c.encode(content, forKey: .content)
            try c.encode(customType, forKey: .customType)
            try c.encode(display, forKey: .display)
            try c.encodeIfPresent(details, forKey: .details)
            if triggerTurn { try c.encode(true, forKey: .triggerTurn) }
            try c.encodeIfPresent(deliverAs, forKey: .deliverAs)
        case .recoverCheckpoint(let token, let operationID), .resumeSession(let token, let operationID):
            try c.encode(token, forKey: .token)
            try c.encode(operationID.uuidString, forKey: .operationID)
        case .getRecoveryOperation(let operationID):
            try c.encode(operationID.uuidString, forKey: .operationID)
        case .setInstructions(let text, let section):
            try c.encode(text, forKey: .text)
            try c.encodeIfPresent(section, forKey: .section)
        case .harness(_, let fields):
            var fieldsContainer = encoder.container(keyedBy: AnyCodingKey.self)
            for (key, value) in fields.sorted(by: { $0.key < $1.key }) where key != "type" && key != "id" {
                try fieldsContainer.encode(value, forKey: AnyCodingKey(key))
            }
        case .holdAtBoundary(let enabled):
            try c.encode(enabled, forKey: .enabled)
        case .abort, .abortRetry, .clearQueue, .getState, .getRestartRecovery, .getSessionStats, .getCommands, .refreshSkills, .getAvailableThinkingLevels, .newSession:
            break
        }
    }
}

/// A key named at run time.
struct AnyCodingKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(_ string: String) { stringValue = string }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

/// One stdin record: a command plus its optional correlation id.
public struct RPCCommandFrame: Encodable, Sendable {
    public var id: String?
    public var command: RPCCommand

    public init(id: String?, command: RPCCommand) {
        self.id = id
        self.command = command
    }

    enum CodingKeys: String, CodingKey { case id }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(id, forKey: .id)
        try command.encode(to: encoder)
    }
}

// MARK: - Responses (stdout)

public struct RPCResponse: Decodable, Hashable, Sendable {
    /// `data`, kept as JSON except where a large payload has a type of its own.
    public enum Payload: Hashable, Sendable {
        case json(JSONValue)
        /// `get_messages`' `data.messages`, decoded in the record's own decode: a long session's
        /// history is one multi-megabyte record, and a JSONValue tree re-encoded to decode it
        /// again cost several times the typed decode.
        case messages([RPCMessage])
    }

    public var id: String?
    public var command: String
    public var success: Bool
    public var payload: Payload?
    public var error: String?
    /// A `getMessagesPage` answer's `next`: the entry the next page starts after; nil on the last page.
    public var nextPage: String?

    public init(id: String? = nil, command: String, success: Bool, data: JSONValue? = nil, error: String? = nil) {
        self.id = id
        self.command = command
        self.success = success
        self.payload = data.map(Payload.json)
        self.error = error
    }

    /// `data` as JSON; nil when it decoded as a typed payload.
    public var data: JSONValue? {
        if case .json(let value) = payload { return value }
        return nil
    }

    /// `get_messages`' messages, from the typed payload or else leniently from the JSON.
    public var messages: [RPCMessage]? {
        switch payload {
        case .messages(let messages): messages
        case .json(let value): try? value["messages"]?.decode([RPCMessage].self)
        case nil: nil
        }
    }

    /// `get_available_thinking_levels`' levels, in pi's order; nil when it failed (a pi without
    /// the command). An empty successful list explicitly says the model has no level control.
    public var thinkingLevels: [String]? {
        guard success, let levels = data?["levels"]?.arrayValue else { return nil }
        return levels.compactMap(\.stringValue)
    }

    enum CodingKeys: String, CodingKey { case id, command, success, data, error }

    private struct MessagesData: Decodable {
        let messages: [RPCMessage]
        let next: String?
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id)
        command = try c.decodeIfPresent(String.self, forKey: .command) ?? ""
        success = try c.decodeIfPresent(Bool.self, forKey: .success) ?? false
        if command == "get_messages", let typed = try? c.decode(MessagesData.self, forKey: .data) {
            payload = .messages(typed.messages)
            nextPage = typed.next
        } else {
            // Anything the typed payload does not fit keeps the lenient path.
            payload = try c.decodeIfPresent(JSONValue.self, forKey: .data).map(Payload.json)
            if command == "get_messages" { nextPage = data?["next"]?.stringValue }
        }
        error = try c.decodeIfPresent(String.self, forKey: .error)
    }
}

// MARK: - Messages

public enum RPCContentBlock: Codable, Hashable, Sendable {
    case text(String)
    /// The reasoning a reader can read, or "" when the provider kept it back (see
    /// `readableThinking`).
    case thinking(String)
    case toolCall(id: String, name: String, arguments: JSONValue?)
    /// `ref` in place of `data` when pi named a saved image instead of sending it (`get_messages`' `images: "refs"`).
    case image(mimeType: String, data: String, ref: RPCImageRef? = nil)
    case unknown(type: String)

    enum CodingKeys: String, CodingKey {
        case type, text, thinking, thinkingSignature, redacted, id, name, arguments, mimeType, data, sha256, byteCount, width, height
    }

    /// What pi-ai writes as the text of Anthropic's `redacted_thinking` (flagged `redacted`);
    /// a streamed `thinking_end` carries it without the flag.
    public static let redactedThinkingPlaceholder = "[Reasoning redacted]"

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decodeIfPresent(String.self, forKey: .type) ?? ""
        switch type {
        case "text":
            self = .text(try c.decodeIfPresent(String.self, forKey: .text) ?? "")
        case "thinking":
            self = .thinking(Self.readableThinking(
                try c.decodeIfPresent(String.self, forKey: .thinking) ?? "",
                signature: try? c.decodeIfPresent(String.self, forKey: .thinkingSignature),
                redacted: (try? c.decodeIfPresent(Bool.self, forKey: .redacted)) ?? false))
        case "toolCall":
            self = .toolCall(
                id: try c.decodeIfPresent(String.self, forKey: .id) ?? "",
                name: try c.decodeIfPresent(String.self, forKey: .name) ?? "",
                arguments: try c.decodeIfPresent(JSONValue.self, forKey: .arguments)
            )
        case "image":
            let sha256 = try c.decodeIfPresent(String.self, forKey: .sha256)
            self = .image(
                mimeType: try c.decodeIfPresent(String.self, forKey: .mimeType) ?? "",
                data: try c.decodeIfPresent(String.self, forKey: .data) ?? "",
                ref: try sha256.map {
                    RPCImageRef(sha256: $0, byteCount: try c.decodeIfPresent(Int.self, forKey: .byteCount) ?? 0,
                                width: try c.decodeIfPresent(Int.self, forKey: .width) ?? 0,
                                height: try c.decodeIfPresent(Int.self, forKey: .height) ?? 0)
                }
            )
        default:
            self = .unknown(type: type)
        }
    }

    /// pi-ai keeps reasoning it cannot show as a thinking block: Anthropic's `redacted_thinking`
    /// (`redacted`, the placeholder as its text), and encrypted or omitted reasoning (OpenAI's
    /// `encrypted_content`, Anthropic's omitted display, a proxy that streams none) with empty
    /// text and the opaque payload in `thinkingSignature`. Those read as "". A summary pi left
    /// only in the signature (OpenRouter's `reasoning_details` without `reasoning` deltas, an
    /// OpenAI Responses reasoning item) is read from there.
    static func readableThinking(_ text: String, signature: String?, redacted: Bool) -> String {
        if redacted { return "" }
        if text.contains(where: { !$0.isWhitespace }) { return normalizedThinking(text) }
        guard let signature, let first = signature.first(where: { !$0.isWhitespace }), first == "[" || first == "{",
              let json = try? JSONSerialization.jsonObject(with: Data(signature.utf8)) else { return "" }
        let parts: [String]
        if let details = json as? [[String: Any]] {
            // openai-completions: reasoning.summary / reasoning.text details (reasoning.encrypted is opaque).
            parts = details.compactMap { detail in
                switch detail["type"] as? String {
                case "reasoning.summary": detail["summary"] as? String
                case "reasoning.text": detail["text"] as? String
                default: nil
                }
            }
        } else if let item = json as? [String: Any], item["type"] as? String == "reasoning" {
            // openai-responses: the reasoning item, its summary first.
            let texts = { (key: String) in ((item[key] as? [[String: Any]]) ?? []).compactMap { $0["text"] as? String } }
            let summary = texts("summary")
            parts = summary.isEmpty ? texts("content") : summary
        } else {
            parts = []
        }
        return normalizedThinking(parts.joined(separator: "\n\n"))
    }

    /// Thinking text as a reader sees it: no whitespace before or after it, and no more than one
    /// blank line anywhere in it (a whitespace-only line counts as blank), so empty summary parts
    /// leave no gap. pi-ai closes every OpenAI Responses summary part with a blank line as it
    /// streams, and joins a finished item's parts with one, empty parts included.
    ///
    /// Growing text only grows its normalized form (it is a prefix-preserving map): a trailing
    /// space it drops mid-stream comes back once the next word follows it.
    public static func normalizedThinking(_ text: String) -> String {
        var result = ""
        var blank = false
        // Split on the UTF-16 newline: it splits "\r\n" too, which is one Character.
        for line in text.components(separatedBy: "\n") {
            if line.allSatisfy(\.isWhitespace) {
                blank = true
                continue
            }
            if !result.isEmpty { result += blank ? "\n\n" : "\n" }
            result += line
            blank = false
        }
        guard let first = result.firstIndex(where: { !$0.isWhitespace }),
              let last = result.lastIndex(where: { !$0.isWhitespace }) else { return "" }
        return first == result.startIndex && result.index(after: last) == result.endIndex ? result : String(result[first...last])
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .text(let text):
            try c.encode("text", forKey: .type)
            try c.encode(text, forKey: .text)
        case .thinking(let thinking):
            try c.encode("thinking", forKey: .type)
            try c.encode(thinking, forKey: .thinking)
        case .toolCall(let id, let name, let arguments):
            try c.encode("toolCall", forKey: .type)
            try c.encode(id, forKey: .id)
            try c.encode(name, forKey: .name)
            try c.encodeIfPresent(arguments, forKey: .arguments)
        case .image(let mimeType, let data, let ref):
            try c.encode("image", forKey: .type)
            try c.encode(mimeType, forKey: .mimeType)
            if let ref {
                try c.encode(ref.sha256, forKey: .sha256)
                try c.encode(ref.byteCount, forKey: .byteCount)
                try c.encode(ref.width, forKey: .width)
                try c.encode(ref.height, forKey: .height)
            } else {
                try c.encode(data, forKey: .data)
            }
        case .unknown(let type):
            try c.encode(type, forKey: .type)
        }
    }
}

/// A saved image as pi names it in history: the SHA-256 (hex) of its bytes, their count, and the pixel size its header
/// gives (0 when the header is not the block's type). Metadata only: the bytes behind it are checked when served.
public struct RPCImageRef: Hashable, Sendable {
    public var sha256: String
    public var byteCount: Int
    public var width: Int
    public var height: Int

    public init(sha256: String, byteCount: Int, width: Int, height: Int) {
        self.sha256 = sha256
        self.byteCount = byteCount
        self.width = width
        self.height = height
    }
}

/// An assistant message's usage as the provider reported it for that call (pi's `Usage`): what the call's
/// prompt carried (`input`, and the cached share of it), what it wrote, and how much of that was reasoning.
public struct RPCUsage: Codable, Hashable, Sendable {
    public var input: Double?
    public var output: Double?
    public var cacheRead: Double?
    public var cacheWrite: Double?
    /// Reasoning tokens, already part of `output`.
    public var reasoning: Double?

    public init(input: Double? = nil, output: Double? = nil, cacheRead: Double? = nil, cacheWrite: Double? = nil, reasoning: Double? = nil) {
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
        self.cacheWrite = cacheWrite
        self.reasoning = reasoning
    }

    /// The prompt of that call, new and cached: what the context held when it was made. nil when
    /// the provider reported none (a zero count is none).
    public var prompt: Int? {
        let total = (input ?? 0) + (cacheRead ?? 0) + (cacheWrite ?? 0)
        return total > 0 && total < Double(Int.max) ? Int(total) : nil
    }

    /// Tokens the model spent reasoning in that call, when the provider said.
    public var reasoningTokens: Int? {
        guard let reasoning, reasoning > 0, reasoning < Double(Int.max) else { return nil }
        return Int(reasoning)
    }
}

/// Pi's bounded persisted log. Outputs are separate tool-result details, not native metadata.
public struct RPCNestedCalls: Codable, Hashable, Sendable {
    public var calls: [RPCNestedCall]
    public var complete: Bool

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let values = (try? c.decode([JSONValue].self, forKey: .calls)) ?? []
        calls = values.prefix(256).compactMap { try? $0.decode(RPCNestedCall.self) }
        complete = (try? c.decode(Bool.self, forKey: .complete)) == true && calls.count == values.count
    }
}

public struct RPCNestedCall: Codable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var status: String
    public var arguments: JSONValue?
    public var argumentsBytes: Int?
    public var durationMs: Double?
    public var error: String?
}

/// Lenient `AgentMessage`: user, assistant, toolResult, bashExecution, or
/// anything pi adds later. A string `content` (user messages) decodes as one
/// text block.
public struct RPCMessage: Codable, Hashable, Sendable {
    public var role: String
    public var content: [RPCContentBlock]
    public var toolName: String?
    public var toolCallId: String?
    public var isError: Bool?
    public var stopReason: String?
    /// Assistant messages with `stopReason: "error"` carry the provider error here.
    public var errorMessage: String?
    public var timestamp: Double?
    /// `custom` messages: extensions mark model-only payloads `display: false`.
    public var customType: String?
    public var display: Bool?
    /// Display-only diagnostics and nested tool output. Pi omits details from model context.
    public var details: JSONValue?
    public var nestedCalls: RPCNestedCalls?
    /// Validated at RPC decoding, not by reparsing tool JSON on the server state queue.
    public var projectAction: NativeProjectAction? = nil
    /// `design_show`'s board card (`NativeThreadMessage.designBoard`), read from its details.
    public var designBoard: UUID? = nil
    /// `compactionSummary` and `branchSummary` messages: what pi summarized, and (compaction)
    /// the context it replaced.
    public var summary: String?
    public var tokensBefore: Double?
    /// `system` messages (pi 0.87's structured prompt): named prompt sections, a null deleting an
    /// earlier one, and the tools added or removed. Decoded only for that role.
    public var sections: [String: String?]?
    public var toolsAdded: [JSONValue]?
    public var toolsRemoved: [JSONValue]?
    /// Assistant messages: the provider and model the request went to (pi's ids).
    public var provider: String?
    public var model: String?
    /// Assistant messages: what the provider reported for the call (decoded only for that role).
    public var usage: RPCUsage?
    /// User messages a Project's owner delivered to its coordinator: the mark its extension saves on the message
    /// (`NativeProjectInput`). Decoded only for that role.
    public var shepherdInput: NativeProjectInput?

    public init(
        role: String, content: [RPCContentBlock], toolName: String? = nil, toolCallId: String? = nil,
        isError: Bool? = nil, stopReason: String? = nil, errorMessage: String? = nil, timestamp: Double? = nil,
        customType: String? = nil, display: Bool? = nil, summary: String? = nil, tokensBefore: Double? = nil,
        sections: [String: String?]? = nil, toolsAdded: [JSONValue]? = nil, toolsRemoved: [JSONValue]? = nil,
        provider: String? = nil, model: String? = nil, details: JSONValue? = nil, usage: RPCUsage? = nil,
        nestedCalls: RPCNestedCalls? = nil, projectAction: NativeProjectAction? = nil
    ) {
        self.role = role
        self.content = content
        self.toolName = toolName
        self.toolCallId = toolCallId
        self.isError = isError
        self.stopReason = stopReason
        self.errorMessage = errorMessage
        self.timestamp = timestamp
        self.customType = customType
        self.display = display
        self.details = details
        self.nestedCalls = nestedCalls
        self.projectAction = projectAction
        self.summary = summary
        self.tokensBefore = tokensBefore
        self.sections = sections
        self.toolsAdded = toolsAdded
        self.toolsRemoved = toolsRemoved
        self.provider = provider
        self.model = model
        self.usage = usage
    }

    enum CodingKeys: String, CodingKey {
        case role, content, toolName, toolCallId, isError, stopReason, errorMessage, timestamp, customType, display
        case summary, tokensBefore, sections, toolsAdded, toolsRemoved, provider, model, usage, details, nestedCalls, shepherdInput
    }

    /// The custom message types whose `details` the thread shows; any other type's are left out.
    public static let customTypesWithDetails: Set<String> = ["shepherd.goal.check", "shepherd-peer-report", "shepherd.hook", "shepherd-child"]

    /// `content` as pi writes it: blocks, or a string that is one text block.
    static func decodeContent<Key: CodingKey>(_ c: KeyedDecodingContainer<Key>, forKey key: Key) -> [RPCContentBlock] {
        if let blocks = try? c.decode([RPCContentBlock].self, forKey: key) { return blocks }
        if let text = try? c.decode(String.self, forKey: key) { return [.text(text)] }
        return []
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        role = try c.decodeIfPresent(String.self, forKey: .role) ?? ""
        content = Self.decodeContent(c, forKey: .content)
        toolName = try c.decodeIfPresent(String.self, forKey: .toolName)
        toolCallId = try c.decodeIfPresent(String.self, forKey: .toolCallId)
        isError = try c.decodeIfPresent(Bool.self, forKey: .isError)
        stopReason = try c.decodeIfPresent(String.self, forKey: .stopReason)
        errorMessage = try c.decodeIfPresent(String.self, forKey: .errorMessage)
        timestamp = try c.decodeIfPresent(Double.self, forKey: .timestamp)
        customType = try c.decodeIfPresent(String.self, forKey: .customType)
        display = try c.decodeIfPresent(Bool.self, forKey: .display)
        if role == "custom", let customType, Self.customTypesWithDetails.contains(customType) {
            details = try? c.decodeIfPresent(JSONValue.self, forKey: .details)
        }
        // Only the roles that carry them: a long history's decode stays as it was.
        switch role {
        case "toolResult":
            nestedCalls = try? c.decodeIfPresent(RPCNestedCalls.self, forKey: .nestedCalls)
            if nestedCalls != nil { details = try? c.decodeIfPresent(JSONValue.self, forKey: .details) }
            else if let toolName, NativeProjectAction.toolNames.contains(toolName),
                    let action = try? c.decodeIfPresent(NativeProjectAction.self, forKey: .details) {
                details = action.details
            } else if let toolName, NativeThreadMessage.designBoardTools.contains(toolName) {
                designBoard = NativeThreadMessage.designBoard(toolName: toolName, details: try? c.decodeIfPresent(JSONValue.self, forKey: .details),
                                                              isError: isError)
                    ?? NativeThreadMessage.takeBoardReceipt(toolName: toolName, isError: isError, content: &content)
            }
            projectAction = NativeProjectAction.receipt(toolName: toolName, details: details, content: content, isError: isError)
        case "compactionSummary", "branchSummary":
            summary = try? c.decodeIfPresent(String.self, forKey: .summary)
            tokensBefore = try? c.decodeIfPresent(Double.self, forKey: .tokensBefore)
        case "system":
            sections = try? c.decodeIfPresent([String: String?].self, forKey: .sections)
            toolsAdded = try? c.decodeIfPresent([JSONValue].self, forKey: .toolsAdded)
            toolsRemoved = try? c.decodeIfPresent([JSONValue].self, forKey: .toolsRemoved)
        case "assistant":
            usage = try? c.decodeIfPresent(RPCUsage.self, forKey: .usage)
            // Two short ids: the error card's facts, and the response timing's header.
            provider = try? c.decodeIfPresent(String.self, forKey: .provider)
            model = try? c.decodeIfPresent(String.self, forKey: .model)
        case "user":
            shepherdInput = try? c.decodeIfPresent(NativeProjectInput.self, forKey: .shepherdInput)
        default:
            break
        }
    }
}

/// An entry pi appended to its session outside a message's own events (`entry_appended`). Only a
/// `custom_message` is something its transcript lists, as `message`: role custom, the content,
/// display and kept details, and the time pi saved it. Every field decodes leniently; `message` is
/// nil for any other type, and for a custom message whose time does not parse.
public struct RPCSessionEntry: Decodable, Hashable, Sendable {
    public var type: String
    public var id: String?
    public var parentID: String?
    public var message: RPCMessage?

    public init(type: String, id: String? = nil, parentID: String? = nil, message: RPCMessage? = nil) {
        self.type = type
        self.id = id
        self.parentID = parentID
        self.message = message
    }

    enum CodingKeys: String, CodingKey {
        case type, id, parentId, timestamp, customType, content, display, details
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type = (try? c.decodeIfPresent(String.self, forKey: .type)) ?? ""
        id = try? c.decodeIfPresent(String.self, forKey: .id)
        parentID = try? c.decodeIfPresent(String.self, forKey: .parentId)
        guard type == "custom_message", let iso = try? c.decodeIfPresent(String.self, forKey: .timestamp),
              let timestamp = Self.milliseconds(iso) else { return }
        let customType = try? c.decodeIfPresent(String.self, forKey: .customType)
        var details: JSONValue?
        if let customType, RPCMessage.customTypesWithDetails.contains(customType) {
            details = try? c.decodeIfPresent(JSONValue.self, forKey: .details)
        }
        message = RPCMessage(
            role: "custom", content: RPCMessage.decodeContent(c, forKey: .content), timestamp: timestamp, customType: customType,
            display: try? c.decodeIfPresent(Bool.self, forKey: .display), details: details
        )
    }

    // Configured once and only parsed with: `date(from:)` is safe from any thread.
    nonisolated(unsafe) private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    nonisolated(unsafe) private static let iso = ISO8601DateFormatter()

    /// pi's ISO time in milliseconds, as `new Date(iso).getTime()` gives it.
    static func milliseconds(_ text: String) -> Double? {
        guard let date = isoFractional.date(from: text) ?? iso.date(from: text) else { return nil }
        return (date.timeIntervalSince1970 * 1000).rounded()
    }
}

/// `compaction_end.result`, and the `compact` command's answer.
public struct RPCCompactionResult: Decodable, Hashable, Sendable {
    public var summary: String?
    public var tokensBefore: Double?
    public var estimatedTokensAfter: Double?
    public var firstKeptEntryId: String?
    /// The saved summary's time, from a harness whose summaries all read alike. pi sends none.
    public var timestamp: Double?

    public init(summary: String? = nil, tokensBefore: Double? = nil, estimatedTokensAfter: Double? = nil, firstKeptEntryId: String? = nil,
                timestamp: Double? = nil) {
        self.timestamp = timestamp
        self.summary = summary
        self.tokensBefore = tokensBefore
        self.estimatedTokensAfter = estimatedTokensAfter
        self.firstKeptEntryId = firstKeptEntryId
    }
}

/// `message_update.assistantMessageEvent`: `type` is one of text_start,
/// text_delta, text_end, thinking_start, thinking_delta, thinking_end,
/// toolcall_start, toolcall_delta, toolcall_end.
public struct RPCAssistantDelta: Decodable, Hashable, Sendable {
    public var type: String
    public var contentIndex: Int?
    /// text_delta / thinking_delta / toolcall_delta chunk.
    public var delta: String?
    /// text_end / thinking_end full block content.
    public var content: String?
    /// toolcall_start call id.
    public var id: String?
    /// toolcall_start tool name.
    public var toolName: String?
    /// toolcall_end completed call.
    public var toolCall: RPCContentBlock?

    enum CodingKeys: String, CodingKey { case type, contentIndex, delta, content, id, toolName, toolCall }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type = try c.decodeIfPresent(String.self, forKey: .type) ?? ""
        contentIndex = try c.decodeIfPresent(Int.self, forKey: .contentIndex)
        delta = try c.decodeIfPresent(String.self, forKey: .delta)
        content = try c.decodeIfPresent(String.self, forKey: .content)
        id = try c.decodeIfPresent(String.self, forKey: .id)
        toolName = try c.decodeIfPresent(String.self, forKey: .toolName)
        toolCall = try c.decodeIfPresent(RPCContentBlock.self, forKey: .toolCall)
    }
}

/// `tool_execution_update.partialResult` / `tool_execution_end.result`.
public struct RPCToolResult: Decodable, Hashable, Sendable {
    public var content: [RPCContentBlock]
    public var details: JSONValue?
    public var projectAction: NativeProjectAction? = nil
    public var designBoard: UUID? = nil

    enum CodingKeys: String, CodingKey { case content, details }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        content = try c.decodeIfPresent([RPCContentBlock].self, forKey: .content) ?? []
        details = try c.decodeIfPresent(JSONValue.self, forKey: .details)
    }
}

/// `extension_ui_request`. Dialog methods (select/confirm/input/editor)
/// expect an `extension_ui_response`; notify/setStatus/setWidget/setTitle/
/// set_editor_text are fire-and-forget.
public struct RPCExtensionUIRequest: Decodable, Hashable, Sendable {
    public var id: String
    public var method: String
    public var title: String?
    public var message: String?
    public var options: [String]?
    /// A harness's adapter says several of `options` may be picked.
    public var multiple: NativeQuestionSelection?
    public var placeholder: String?
    public var prefill: String?
    /// Milliseconds; pi auto-resolves the dialog when it elapses.
    public var timeout: Double?
    public var notifyType: String?
    public var statusKey: String?
    public var statusText: String?
    public var widgetKey: String?
    public var widgetLines: [String]?
    public var widgetPlacement: String?
    public var text: String?

    enum CodingKeys: String, CodingKey {
        case id, method, title, message, options, multiple, placeholder, prefill, timeout, notifyType
        case statusKey, statusText, widgetKey, widgetLines, widgetPlacement, text
    }

    /// One the host raises itself, for a harness whose features it runs (`KestrelFeatures`).
    public init(id: String, method: String, title: String? = nil, message: String? = nil, options: [String]? = nil,
                placeholder: String? = nil, statusKey: String? = nil, statusText: String? = nil,
                widgetKey: String? = nil, widgetLines: [String]? = nil) {
        self.id = id
        self.method = method
        self.title = title
        self.message = message
        self.options = options
        self.placeholder = placeholder
        self.statusKey = statusKey
        self.statusText = statusText
        self.widgetKey = widgetKey
        self.widgetLines = widgetLines
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        method = try c.decodeIfPresent(String.self, forKey: .method) ?? ""
        title = try c.decodeIfPresent(String.self, forKey: .title)
        message = try c.decodeIfPresent(String.self, forKey: .message)
        options = try c.decodeIfPresent([String].self, forKey: .options)
        multiple = try c.decodeIfPresent(NativeQuestionSelection.self, forKey: .multiple)
        placeholder = try c.decodeIfPresent(String.self, forKey: .placeholder)
        prefill = try c.decodeIfPresent(String.self, forKey: .prefill)
        timeout = try c.decodeIfPresent(Double.self, forKey: .timeout)
        notifyType = try c.decodeIfPresent(String.self, forKey: .notifyType)
        statusKey = try c.decodeIfPresent(String.self, forKey: .statusKey)
        statusText = try c.decodeIfPresent(String.self, forKey: .statusText)
        widgetKey = try c.decodeIfPresent(String.self, forKey: .widgetKey)
        widgetLines = try c.decodeIfPresent([String].self, forKey: .widgetLines)
        widgetPlacement = try c.decodeIfPresent(String.self, forKey: .widgetPlacement)
        text = try c.decodeIfPresent(String.self, forKey: .text)
    }
}

// MARK: - Events (stdout)

public enum RPCEvent: Decodable, Hashable, Sendable {
    case agentStart
    case agentEnd(messages: [RPCMessage], willRetry: Bool)
    case agentSettled
    case sessionInfoChanged(name: String?)
    /// The engine's native skill-file watchers invalidated the cached catalog.
    case skillsChanged
    case sessionStatsChanged
    case skillsWatchError(String)
    case turnStart
    /// Muse completed a pass and will run queued input without ending the run.
    case queuedTurnCompleted
    case turnEnd(message: RPCMessage?, toolResults: [RPCMessage])
    case messageStart(message: RPCMessage)
    /// pi's `usage` rides every delta; nothing reads it, and decoding it cost most of a delta's
    /// decode, so it is left in the record.
    case messageUpdate(delta: RPCAssistantDelta)
    case messageEnd(message: RPCMessage)
    /// `parentToolCallId` names the call a nested one runs inside (a codemode script's calls to
    /// other tools); a top-level call has none.
    case toolExecutionStart(toolCallId: String, toolName: String, args: JSONValue?, parentToolCallId: String? = nil)
    case toolExecutionUpdate(toolCallId: String, toolName: String, args: JSONValue?, partialResult: RPCToolResult?, parentToolCallId: String? = nil)
    case toolExecutionEnd(toolCallId: String, toolName: String, result: RPCToolResult?, isError: Bool, parentToolCallId: String? = nil)
    case queueUpdate(steering: [String], followUp: [String])
    case extensionUIRequest(RPCExtensionUIRequest)
    /// A harness's adapter takes back a question no one answered: its card goes.
    case dialogWithdrawn(id: String)
    case extensionError(extensionPath: String?, event: String?, error: String)
    /// `reason`: manual, threshold, or overflow.
    case compactionStart(reason: String?)
    /// `result` when it succeeded; `aborted` when it was stopped; otherwise `errorMessage` says
    /// why it failed. `willRetry`: an overflow compaction pi retries the prompt after.
    case compactionEnd(reason: String?, result: RPCCompactionResult?, aborted: Bool, willRetry: Bool, errorMessage: String?)
    /// pi retries a request that failed in a way worth retrying: `attempt` of `maxAttempts`,
    /// after `delayMs`.
    case autoRetryStart(attempt: Int, maxAttempts: Int, delayMs: Double, errorMessage: String?)
    /// The retries are over: one worked, or they ran out (or were stopped).
    case autoRetryEnd(success: Bool)
    /// An entry pi saved outside a message's events: a cache warm, extension state, a custom message.
    case entryAppended(entry: RPCSessionEntry)
    /// A harness asks the host to run a tool it registered (`RPCCommand.registerTools`); the host answers with
    /// `RPCCommand.toolResponse` under the same id.
    /// `toolCallId` is the model's call it answers, when the harness says (`ShepherdHostTools` ties a helper it starts to it).
    case toolRequest(id: String, toolName: String, arguments: JSONValue?, toolCallId: String? = nil)
    /// The harness no longer waits for that call's answer (the run was stopped, or it timed out): `reason` is
    /// `aborted`, `cancelled` or `timeout`.
    case toolCancel(id: String, reason: String?)
    /// Kestrel asks the host before a step goes on (`<kind>_request`: `tool_gate`, `tool_result`, `settle_gate`,
    /// `input_gate`), or for a remote MCP server's sign-in (`mcp_credential`); Claude Code's adapter also tells of a compaction
    /// this way (`compaction_hook`), and an adapter of a hook process that left before its gate's answer (`tool_gate_lost`);
    /// nothing answers either. The host answers with `RPCCommand.harness("<kind>_response", …)` under the same id. `fields` is the
    /// whole record.
    case harnessRequest(kind: String, id: String, fields: JSONValue)
    /// A run is held before its next model request (`RPCCommand.holdAtBoundary`): everything before it has been sent.
    case boundaryHeld
    /// A reopened thread's adapter has asked again every question its harness still held (`MuseBridge`).
    case questionsRestored
    /// A harness's reply is over but the run goes on until the background work it names ends (`ClaudeAdapter`); nil
    /// when that wait is over.
    case backgroundWait(on: String?)
    /// All the background work a harness's agent has while any of it runs; empty once none does (`ClaudeAdapter`).
    case backgroundTasks([RPCBackgroundTask])
    /// A harness or adapter's own timing mark for the model request in flight (`sent`, `headers`, `firstEvent`,
    /// `message`). `seq` correlates across requests when given; nil attaches to the current request.
    case responseTiming(seq: Int?, mark: ResponseTimingMark, at: Double)
    case unknown(type: String)

    enum CodingKeys: String, CodingKey {
        case id, arguments
        case type, messages, willRetry, message, toolResults, assistantMessageEvent
        case toolCallId, parentToolCallId, toolName, args, partialResult, result, isError, steering, followUp
        case extensionPath, event, error, reason, aborted, errorMessage
        case attempt, maxAttempts, delayMs, success, entry, name, on, tasks
        case seq, mark, at
    }

    /// A nested call's parent id. A value that is not a non-empty string is no parent: a malformed
    /// field must not cost the event.
    private static func parent(_ c: KeyedDecodingContainer<CodingKeys>) -> String? {
        guard let id = (try? c.decodeIfPresent(String.self, forKey: .parentToolCallId)) ?? nil, !id.isEmpty else { return nil }
        return id
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decodeIfPresent(String.self, forKey: .type) ?? ""
        switch type {
        case "agent_start":
            self = .agentStart
        case "agent_end":
            self = .agentEnd(
                messages: try c.decodeIfPresent([RPCMessage].self, forKey: .messages) ?? [],
                willRetry: try c.decodeIfPresent(Bool.self, forKey: .willRetry) ?? false
            )
        case "agent_settled":
            self = .agentSettled
        case "session_info_changed":
            self = .sessionInfoChanged(name: try c.decodeIfPresent(String.self, forKey: .name))
        case "session_stats_changed":
            self = .sessionStatsChanged
        case "skills_changed":
            self = .skillsChanged
        case "skills_watch_error":
            self = .skillsWatchError(try c.decodeIfPresent(String.self, forKey: .error) ?? "Skill observation failed")
        case "turn_start":
            self = .turnStart
        case "queued_turn_completed": self = .queuedTurnCompleted
        case "turn_end":
            self = .turnEnd(
                message: try c.decodeIfPresent(RPCMessage.self, forKey: .message),
                toolResults: try c.decodeIfPresent([RPCMessage].self, forKey: .toolResults) ?? []
            )
        case "message_start":
            self = .messageStart(message: try c.decode(RPCMessage.self, forKey: .message))
        case "message_update":
            self = .messageUpdate(delta: try c.decode(RPCAssistantDelta.self, forKey: .assistantMessageEvent))
        case "message_end":
            self = .messageEnd(message: try c.decode(RPCMessage.self, forKey: .message))
        case "tool_execution_start":
            self = .toolExecutionStart(
                toolCallId: try c.decodeIfPresent(String.self, forKey: .toolCallId) ?? "",
                toolName: try c.decodeIfPresent(String.self, forKey: .toolName) ?? "",
                args: try c.decodeIfPresent(JSONValue.self, forKey: .args),
                parentToolCallId: Self.parent(c)
            )
        case "tool_execution_update":
            self = .toolExecutionUpdate(
                toolCallId: try c.decodeIfPresent(String.self, forKey: .toolCallId) ?? "",
                toolName: try c.decodeIfPresent(String.self, forKey: .toolName) ?? "",
                args: try c.decodeIfPresent(JSONValue.self, forKey: .args),
                partialResult: try c.decodeIfPresent(RPCToolResult.self, forKey: .partialResult),
                parentToolCallId: Self.parent(c)
            )
        case "tool_execution_end":
            let name = try c.decodeIfPresent(String.self, forKey: .toolName) ?? ""
            let isError = try c.decodeIfPresent(Bool.self, forKey: .isError) ?? false
            var result = try c.decodeIfPresent(RPCToolResult.self, forKey: .result)
            if let value = result {
                result?.projectAction = NativeProjectAction.receipt(toolName: name, details: value.details, content: value.content, isError: isError)
                if var boardResult = result, NativeThreadMessage.designBoardTools.contains(name) {
                    boardResult.designBoard = NativeThreadMessage.designBoard(toolName: name, details: value.details, isError: isError)
                        ?? NativeThreadMessage.takeBoardReceipt(toolName: name, isError: isError, content: &boardResult.content)
                    result = boardResult
                }
            }
            self = .toolExecutionEnd(
                toolCallId: try c.decodeIfPresent(String.self, forKey: .toolCallId) ?? "",
                toolName: name, result: result, isError: isError, parentToolCallId: Self.parent(c)
            )
        case "questions_restored":
            self = .questionsRestored
        case "queue_update":
            self = .queueUpdate(
                steering: try c.decodeIfPresent([String].self, forKey: .steering) ?? [],
                followUp: try c.decodeIfPresent([String].self, forKey: .followUp) ?? []
            )
        case "extension_ui_request":
            self = .extensionUIRequest(try RPCExtensionUIRequest(from: decoder))
        case "extension_ui_withdraw":
            self = .dialogWithdrawn(id: (try? c.decodeIfPresent(String.self, forKey: .id)) ?? "")
        case "extension_error":
            self = .extensionError(
                extensionPath: try c.decodeIfPresent(String.self, forKey: .extensionPath),
                event: try c.decodeIfPresent(String.self, forKey: .event),
                error: try c.decodeIfPresent(String.self, forKey: .error) ?? ""
            )
        case "compaction_start":
            self = .compactionStart(reason: try? c.decodeIfPresent(String.self, forKey: .reason))
        case "compaction_end":
            self = .compactionEnd(
                reason: try? c.decodeIfPresent(String.self, forKey: .reason),
                result: try? c.decodeIfPresent(RPCCompactionResult.self, forKey: .result),
                aborted: (try? c.decodeIfPresent(Bool.self, forKey: .aborted)) ?? false,
                willRetry: (try? c.decodeIfPresent(Bool.self, forKey: .willRetry)) ?? false,
                errorMessage: try? c.decodeIfPresent(String.self, forKey: .errorMessage)
            )
        case "auto_retry_start":
            self = .autoRetryStart(
                attempt: (try? c.decodeIfPresent(Int.self, forKey: .attempt)) ?? 1,
                maxAttempts: (try? c.decodeIfPresent(Int.self, forKey: .maxAttempts)) ?? 0,
                delayMs: (try? c.decodeIfPresent(Double.self, forKey: .delayMs)) ?? 0,
                errorMessage: try? c.decodeIfPresent(String.self, forKey: .errorMessage)
            )
        case "auto_retry_end":
            self = .autoRetryEnd(success: (try? c.decodeIfPresent(Bool.self, forKey: .success)) ?? false)
        case "entry_appended":
            self = .entryAppended(entry: (try? c.decodeIfPresent(RPCSessionEntry.self, forKey: .entry)) ?? RPCSessionEntry(type: ""))
        case "tool_request":
            self = .toolRequest(id: (try? c.decodeIfPresent(String.self, forKey: .id)) ?? "",
                                toolName: (try? c.decodeIfPresent(String.self, forKey: .toolName)) ?? "",
                                arguments: try? c.decodeIfPresent(JSONValue.self, forKey: .arguments),
                                toolCallId: try? c.decodeIfPresent(String.self, forKey: .toolCallId))
        case "tool_cancel":
            self = .toolCancel(id: (try? c.decodeIfPresent(String.self, forKey: .id)) ?? "",
                               reason: try? c.decodeIfPresent(String.self, forKey: .reason))
        case "tool_gate_request", "tool_result_request", "settle_gate_request", "input_gate_request", "mcp_credential_request",
             "compaction_hook_request", "tool_gate_lost_request":
            self = .harnessRequest(kind: String(type.dropLast("_request".count)),
                                   id: (try? c.decodeIfPresent(String.self, forKey: .id)) ?? "",
                                   fields: (try? JSONValue(from: decoder)) ?? .object([:]))
        case "boundary_held":
            self = .boundaryHeld
        case "background_wait":
            self = .backgroundWait(on: try? c.decodeIfPresent(String.self, forKey: .on))
        case "background_tasks":
            self = .backgroundTasks((try? c.decodeIfPresent([RPCBackgroundTask].self, forKey: .tasks)) ?? [])
        case "response_timing":
            if let mark = try? c.decode(ResponseTimingMark.self, forKey: .mark),
               let at = try? c.decode(Double.self, forKey: .at), at.isFinite, at > 0 {
                self = .responseTiming(seq: try? c.decodeIfPresent(Int.self, forKey: .seq), mark: mark, at: at)
            } else {
                self = .unknown(type: type)
            }
        default:
            self = .unknown(type: type)
        }
    }
}

/// One stdout record: a response to one of our commands, or an event.
public enum RPCIncoming: Decodable, Sendable {
    case response(RPCResponse)
    case event(RPCEvent)

    enum CodingKeys: String, CodingKey { case type }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if try c.decodeIfPresent(String.self, forKey: .type) == "response" {
            self = .response(try RPCResponse(from: decoder))
        } else {
            self = .event(try RPCEvent(from: decoder))
        }
    }
}
