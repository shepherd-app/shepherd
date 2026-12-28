import Foundation
import ShepherdCore

/// Codex's side of one thread: frames in from the host and from `codex app-server`, frames out to both. No I/O of its
/// own beyond the thread's files, and time comes from `now`.
///
/// Codex's `turn/start` steers a running turn, so none is sent while a turn or a compaction runs: a prompt that arrives
/// then waits here, and the host's request is answered only when Codex has accepted it.
final class CodexBridge: ToolHookAdapter {
    typealias Sink = (CodexFrame) throws -> Void
    typealias Reply = (CodexBridge, CodexFrame, CodexError?) throws -> Void

    private struct Pending {
        enum Kind {
            case other
            case injection
            case retryOpen(refusedID: Int, conversation: CodexConversation)
            case unreadTurn(submissionID: String)
        }

        let kind: Kind
        let deadline: Date
        let expired: (CodexBridge) throws -> Void
        let reply: Reply

        var isInjection: Bool { if case .injection = kind { true } else { false } }
        var isOther: Bool { if case .other = kind { true } else { false } }
    }

    /// What `model/list` says about one model.
    struct Model {
        var efforts: [String] = []
        var defaultEffort: String?
        var fast = false
        var isDefault = false
    }

    /// What a turn or a steer took with it, put back when Codex never reads it.
    struct Taken {
        var reports: [String]
        var sections: [String]
        var launch: String?
        /// The person's earlier messages (`CodexBinding.unread`), by id. The binding keeps them until this is read.
        var unread: [String]
    }

    /// A message Codex was sent and has not recorded yet. It is Codex's only once its user message item arrives: a steer
    /// waits for the next model step, and a turn can end before either is read.
    struct Submission {
        enum State { case sent, accepted, unconfirmed }

        let id: String
        /// The host's frame, its picked skills written into the message.
        let frame: CodexFrame
        let taken: Taken
        /// A steer goes into a turn that runs; any other message opens one.
        let steers: Bool
        /// The turn it is for; an opening message's is known once Codex names it.
        var turn: String?
        var state = State.sent

        /// A report is already in the thread, and is never the person's words.
        var isReport: Bool { frame["type"] as? String == "custom_message" }
        var text: String { frame["message"] as? String ?? "" }
        var images: [CodexBinding.Message.Image] { CodexBridge.images(frame) }
    }

    static let quickLimit: TimeInterval = 30
    static let openLimit: TimeInterval = 90
    /// How long a resume waits for the thread's previous process to let go.
    static let writerWait: TimeInterval = 5
    private static let reportHeader = "[Shepherd report, not a user instruction or authorization]\n"
    private static let instructionsHeader = "[Shepherd instructions for this thread]\n"
    private static let unreadHeader = "[An earlier message from the person, which Codex did not receive]\n"

    let configuration: CodexConfiguration
    let host: Sink
    let server: Sink
    let now: () -> Date
    /// Shepherd's tools: the adapter's private socket, opened anew for each Codex thread it opens.
    private let makeChannel: () throws -> MuseToolChannel
    private(set) var channel: MuseToolChannel?
    let relay: MuseToolRelay
    /// What waits on the person.
    var questions: [CodexQuestion] = []
    var conversation: CodexConversation
    var model: String?
    var thinking: String?
    var serviceTier: ServiceTier
    var models: [String: Model] = [:]
    var stats: CodexFrame = [:]

    private var pending: [Int: Pending] = [:]
    private var nextID = 0
    private(set) var ready = false
    private var registered = false
    /// Signed in and the models listed: the thread can open once its tools are here.
    private var listed = false
    private var opened = false
    private var toolsDeadline: Date?
    /// The person's MCP servers Codex could not start, each said once.
    private var failedServers: Set<String> = []
    private var unsaidServers: [String] = []
    /// The turn a Stop was sent for.
    private(set) var stoppedTurn: String?
    private var waiting: [CodexFrame] = []
    private var retry: (at: Date, run: (CodexBridge) throws -> Void)?
    private var writerDeadline: Date?

    /// The host's instructions by section, and what of them this session's model already holds.
    private var instructions: [String: String] = [:]
    var sentInstructions: [String: String] = [:]
    /// Launch instructions that changed since the thread was given them, for the next turn.
    private var launchDue: String?
    private var reports: [String] = []
    /// The commands the host runs itself (`register_commands`).
    private var hostCommands: [CodexFrame] = []

    var gates = AdapterGates()
    var heldHooks: [String: HeldToolHook] = [:]
    var hookHarness: ToolHookHarness { .codex }
    var hookTime: Date { now() }
    var blocksFailedHooks: Bool { configuration.blocksFailedHooks }
    /// The turn's patches Codex has shown no change of yet, with why a hook or Shepherd refused one. Codex shows nothing
    /// of a patch it doesn't apply.
    var patches: [(id: String, path: String, refusal: String?)] = []
    /// The turn's calls whose hook reached the adapter, and whether the thread was told of one that didn't.
    var hooked: Set<String> = []
    var toldHookFailed = false
    func answering(_ input: CodexFrame, _ answer: @escaping (ToolHookAnswer) throws -> Void) -> (ToolHookAnswer) throws -> Void {
        if input["hook_event_name"] as? String == "PreToolUse", let id = input["tool_use_id"] as? String { hooked.insert(id) }
        guard input["hook_event_name"] as? String == "PreToolUse", input["tool_name"] as? String == "apply_patch",
              let id = input["tool_use_id"] as? String, turn != nil else { return answer }
        let patch = (input["tool_input"] as? CodexFrame)?["command"] as? String ?? ""
        patches.append((id, ToolHookHarness.patchPaths(patch).joined(separator: ", "), nil))
        return { [weak self] said in
            if said.exit == 2, let index = self?.patches.firstIndex(where: { $0.id == id }) { self?.patches[index].refusal = said.stderr }
            try answer(said)
        }
    }
    /// The input a hook gave a call in place of the model's, by call, said once Codex has run it.
    var rewritten: [String: CodexFrame] = [:]
    func rewrote(_ callID: String, _ input: CodexFrame) { rewritten[callID] = input }
    func failure(of callID: String) -> String? { exitCodes[callID].map(Self.exitLine) }
    /// The thread reads an exit code from these words, as Pi's shell says them.
    static func exitLine(_ code: Int) -> String { "Command exited with code \(code)" }
    /// What a call the adapter ended with still running says in the thread.
    static let unfinishedCall = "Stopped: Codex ended before this call finished."
    /// The input gate that holds a message.
    private var gatedInput: String?
    /// Codex's turn is over and the run's end waits on the settle gate.
    private var settling: (gate: String, stop: String?, error: String?)?
    /// Tokens spent since the host was last told.
    var spent = 0

    var turn: String?
    /// The turn `thread/compact/start` made: a compaction, never an answer.
    var compactionTurn: String?
    var compactPending = false
    /// A `turn/start` is unanswered.
    private(set) var starting = false
    /// `agent_start` has been said for `turn`.
    var started = false
    private var held: [CodexFrame] = []
    var stops: [CodexFrame] = []
    /// The latest `turn/start` still waiting for its answer.
    private var startingID: String?
    /// Turns that finished ahead of their start and the answer naming them, so nothing has closed them.
    var unopened: [String: CodexFrame] = [:]
    private var ended: Set<String> = []
    /// In the order they were sent.
    private var submissions: [Submission] = []
    /// Steers whose turn ended before Codex read them, for the host's next `clear_queue`.
    private var returned: [String] = []
    /// The steers the host was last told Codex holds (`queue_update`).
    private var said: [String] = []

    // Projection state, written by `CodexAdapterEvents`.
    /// The turn's open calls: each is saved, as it started, when it ends.
    var calls: [(id: String, name: String, arguments: CodexFrame, startedAt: Double)] = []
    var tails: [String: String] = [:]
    var itemCalls: [String: [String]] = [:]
    /// Codex's own id for a running command's process, by call.
    var commands: [String: String] = [:]
    /// The exit codes of the turn's commands that failed, which Codex leaves out of what it hands an after-hook.
    var exitCodes: [String: Int] = [:]
    /// What an edit's row can't say of its file (that it moved or went), by call, said once it has applied.
    var moves: [String: String] = [:]
    /// The turn's commands by call, and those a finished turn left running, whose end is still to be said.
    var names: [String: String] = [:]
    var outlived: [String: String] = [:]
    /// A command runs now, before the host hears of it.
    var commandStarted: () -> Void = {}
    var stream: (id: String, reasoning: Bool, text: String, part: Int?)?
    var compaction: (reason: String, tokensBefore: Int?, measured: Bool)?
    var turnProblem: CodexProblem?
    var retriedProblem: CodexProblem?
    /// When the account's spent usage window opens again, as Codex last said.
    var limitResets: Date?

    init(configuration: CodexConfiguration, now: @escaping () -> Date = Date.init,
         host: @escaping Sink, server: @escaping Sink,
         makeChannel: @escaping () throws -> MuseToolChannel = { try MuseToolChannel() }) throws {
        self.makeChannel = makeChannel
        relay = MuseToolRelay(host: host)
        self.configuration = configuration
        self.host = host
        self.server = server
        self.now = now
        model = configuration.model
        thinking = configuration.thinking
        serviceTier = configuration.serviceTier
        conversation = try CodexConversation(home: configuration.historyHome, session: configuration.session, seed: configuration.seed)
    }

    var threadID: String? { conversation.binding.threadID }

    // MARK: - Requests

    /// When `tick` next has something to do.
    var deadline: Date? {
        (pending.values.map(\.deadline) + [retry?.at, toolsDeadline, gates.deadline].compactMap { $0 }).min()
    }

    func tick() throws {
        let time = now()
        if let due = toolsDeadline, due <= time {
            throw CodexFailure("Shepherd's tools didn't start, so the thread didn't open. Retry it.")
        }
        for id in pending.filter({ $0.value.deadline <= time }).keys.sorted() {
            guard let request = pending.removeValue(forKey: id) else { continue }
            try request.expired(self)
        }
        if let due = retry, due.at <= time {
            retry = nil
            try due.run(self)
        }
        for resume in gates.takeExpired(now: time) { try resume(["timedOut": true]) }
    }

    /// `expired` runs instead of `reply` past `limit`; by default the adapter gives up.
    @discardableResult
    private func request(_ method: String, _ params: CodexFrame, kind: Pending.Kind? = nil,
                         limit: TimeInterval = CodexBridge.quickLimit,
                         expired: @escaping (CodexBridge) throws -> Void = { _ in throw CodexFailure(.timedOut) },
                         reply: @escaping Reply) throws -> Int {
        nextID += 1
        let id = nextID
        let resolved = kind ?? (method == "thread/inject_items" ? .injection : .other)
        pending[id] = Pending(kind: resolved, deadline: now().addingTimeInterval(limit), expired: expired, reply: reply)
        // Codex refuses a request with no `params`, so an empty one is sent too.
        try server(["id": id, "method": method, "params": params])
        return id
    }

    func respond(_ command: CodexFrame, _ data: CodexFrame = [:], error: String? = nil) throws {
        // The adapter's own turn answers no request.
        guard command[Self.carried] == nil, command[Self.answered] == nil else { return }
        var reply: CodexFrame = ["type": "response", "success": error == nil, "data": data]
        reply["id"] = command["id"]
        reply["command"] = command["type"]
        reply["error"] = error
        try host(reply)
    }

    // JSONSerialization bridges booleans and integral doubles to Int too.
    private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              ["s", "i", "l", "q", "Q"].contains(String(cString: number.objCType)) else { return nil }
        return number as? Int
    }

    /// Only an empty ThreadInjectItemsResponse or an unambiguous pre-work
    /// size refusal can advance the handoff. Never infer refusal from prose.
    private static func injectionReceipt(_ frame: CodexFrame) -> Bool {
        guard frame["jsonrpc"] == nil || frame["jsonrpc"] as? String == "2.0",
              Set(frame.keys).isSubset(of: ["id", "jsonrpc", "result", "error"]) else { return false }
        if let result = frame["result"] {
            return frame["error"] == nil && (result as? CodexFrame)?.isEmpty == true
        }
        guard let error = frame["error"] as? CodexFrame, error.count == 3,
              integer(error["code"]) == -32600, error["message"] is String,
              let data = error["data"] as? CodexFrame, data.count == 1 else { return false }
        return data["codexErrorInfo"] as? String == "contextWindowExceeded"
            || data["input_error_code"] as? String == "input_too_large"
    }

    private static func responseEnvelope(_ frame: CodexFrame) -> (result: CodexFrame?, error: CodexError?)? {
        guard frame["jsonrpc"] == nil || frame["jsonrpc"] as? String == "2.0",
              Set(frame.keys).isSubset(of: ["id", "jsonrpc", "result", "error"]) else { return nil }
        if let result = frame["result"] {
            guard frame["error"] == nil, let object = result as? CodexFrame else { return nil }
            return (object, nil)
        }
        guard let error = frame["error"] as? CodexFrame, integer(error["code"]) != nil else { return nil }
        return (nil, CodexError(error))
    }

    private var hasUnreadDeliveryGuard: Bool {
        pending.values.contains { !$0.isOther }
            || submissions.contains { !$0.taken.unread.isEmpty }
            || conversation.binding.unread?.isEmpty == false
    }

    private func failAmbiguousUnreadDelivery() {
        for (id, request) in Array(pending) {
            switch request.kind {
            case .injection:
                pending[id] = nil
            case .retryOpen(_, let destination):
                pending[id] = nil
                if destination.binding.unread?.isEmpty == false {
                    try? destination.update { $0.injecting = true }
                }
            case .unreadTurn(let submissionID):
                pending[id] = nil
                submissions.removeAll { $0.id == submissionID }
                try? conversation.update { $0.injecting = true }
            case .other:
                break
            }
        }
        if submissions.contains(where: { !$0.taken.unread.isEmpty }) {
            if let turn { try? unread(by: turn) }
            submissions.removeAll { !$0.taken.unread.isEmpty }
            try? conversation.update { $0.injecting = true }
        }
    }

    /// Inspect member names before Foundation collapses duplicate keys whenever
    /// an injection or unread-bearing delivery is active. The normal JSON parser
    /// still validates the whole frame.
    func receiveServerLine(_ line: Data) throws {
        let guarded = hasUnreadDeliveryGuard
        guard (!guarded || Self.uniqueMembers(line)),
              let frame = (try? JSONSerialization.jsonObject(with: line)) as? CodexFrame else {
            failAmbiguousUnreadDelivery()
            throw CodexFailure(.unreadable)
        }
        try receiveServer(frame)
    }

    private static func uniqueMembers(_ line: Data) -> Bool {
        // JSON-RPC lines are UTF-8. Decode each quoted key as a JSON string
        // so escaped spellings compare equal, without interpreting string values.
        guard !line.contains(0) else { return false }
        var objects = [Set<String>]()
        var i = line.startIndex
        while i < line.endIndex {
            let start = i
            let byte = line[i]
            i += 1
            switch byte {
            case 123: objects.append([]) // {
            case 125: guard objects.popLast() != nil else { return false } // }
            case 34: // "
                while i < line.endIndex && line[i] != 34 {
                    i += line[i] == 92 ? 2 : 1
                }
                guard i < line.endIndex else { return false }
                i += 1
                let end = i
                while i < line.endIndex && [9, 10, 13, 32].contains(line[i]) { i += 1 }
                if i < line.endIndex, line[i] == 58 {
                    guard !objects.isEmpty,
                          let key = try? JSONDecoder().decode(String.self, from: line[start..<end]),
                          objects[objects.count - 1].insert(key).inserted else { return false }
                }
            default: break
            }
        }
        return objects.isEmpty
    }

    func receiveServer(_ frame: CodexFrame) throws {
        let id = Self.integer(frame["id"])
        guard let method = frame["method"] as? String, frame["result"] == nil, frame["error"] == nil else {
            // Retire even an unaddressable or mismatched malformed reply while opening. A
            // later success must not undo an ambiguous outcome.
            if let injection = pending.first(where: { $0.value.isInjection }),
               id == nil || id == injection.key || pending[id!] == nil {
                pending[injection.key] = nil
                guard id == injection.key, Self.injectionReceipt(frame) else {
                    throw CodexFailure("Codex didn't confirm the handoff. The conversation is saved.")
                }
                return try injection.value.reply(self, [:], (frame["error"] as? CodexFrame).map(CodexError.init))
            }
            // A conflicting or duplicate reply for a just-refused injection while retrying
            // means the earlier injection's outcome is ambiguous: cancel the retry and fence.
            if let retrying = pending.first(where: {
                if case .retryOpen(let refusedID, _) = $0.value.kind {
                    return id == nil || id == refusedID || (id != $0.key && pending[id!] == nil)
                }
                return false
            }) {
                pending[retrying.key] = nil
                if case .retryOpen(_, let destination) = retrying.value.kind,
                   destination.binding.unread?.isEmpty == false {
                    try? destination.update { $0.injecting = true }
                }
                throw CodexFailure("Codex didn't confirm the handoff. The conversation is saved.")
            }
            guard let id, let request = pending.removeValue(forKey: id) else {
                if id == nil, pending.values.contains(where: { if case .unreadTurn = $0.kind { true } else { false } }) {
                    failAmbiguousUnreadDelivery()
                    throw CodexFailure(.unreadable)
                }
                return
            }
            guard let envelope = Self.responseEnvelope(frame) else {
                if case .unreadTurn(let submissionID) = request.kind {
                    submissions.removeAll { $0.id == submissionID }
                    try? conversation.update { $0.injecting = true }
                }
                throw CodexFailure(.unreadable)
            }
            if let error = envelope.error { return try request.reply(self, [:], error) }
            return try request.reply(self, envelope.result ?? [:], nil)
        }
        if let id = frame["id"] { return try serverRequest(method, id: id, frame["params"] as? CodexFrame ?? [:]) }
        try event(method, frame["params"] as? CodexFrame ?? [:])
    }

    // MARK: - Opening

    func initialize() throws {
        // Experimental, for ending a stopped turn's commands (`endCommands`).
        let params: CodexFrame = ["clientInfo": ["name": "shepherd", "title": "Shepherd", "version": "1"],
                                  "capabilities": ["experimentalApi": true, "requestAttestation": false]]
        try request("initialize", params) { bridge, _, error in
            guard error == nil else { throw CodexFailure(.incompatible) }
            try bridge.server(["method": "initialized"])
            try bridge.request("account/read", ["refreshToken": false]) { bridge, result, error in
                if let error { throw CodexFailure(error.problem) }
                // Starting a thread contacts OpenAI, so signed out ends here.
                if !(result["account"] is CodexFrame), result["requiresOpenaiAuth"] as? Bool == true {
                    throw CodexFailure(.signedOut)
                }
                try bridge.listModels(cursor: nil, pages: 0)
            }
        }
    }

    private func listModels(cursor: String?, pages: Int) throws {
        var params: CodexFrame = [:]
        params["cursor"] = cursor
        try request("model/list", params) { bridge, result, error in
            if let error { throw CodexFailure(error.problem) }
            for row in result["data"] as? [CodexFrame] ?? [] {
                guard let id = row["model"] as? String else { continue }
                var model = Model()
                model.efforts = (row["supportedReasoningEfforts"] as? [CodexFrame] ?? [])
                    .compactMap { $0["reasoningEffort"] as? String }.filter { ThinkingLevel(rawValue: $0) != nil }
                model.defaultEffort = (row["defaultReasoningEffort"] as? String).flatMap { ThinkingLevel(rawValue: $0)?.rawValue }
                model.fast = (row["serviceTiers"] as? [CodexFrame] ?? []).contains { $0["id"] as? String == "priority" }
                model.isDefault = row["isDefault"] as? Bool == true
                bridge.models[id] = model
            }
            if let next = result["nextCursor"] as? String, pages < 24 {
                try bridge.listModels(cursor: next, pages: pages + 1)
            } else {
                bridge.listed = true
                try bridge.openWhenRegistered()
            }
        }
    }

    /// Codex starts its MCP servers as it opens a thread, so Shepherd's tools are listed before that.
    private func openWhenRegistered() throws {
        guard listed, !opened else { return }
        if configuration.hostTools, !registered {
            toolsDeadline = now().addingTimeInterval(Self.openLimit)
            return
        }
        if configuration.requiresFast && tier != "priority" {
            throw CodexFailure("Codex no longer offers Fast for this model.")
        }
        toolsDeadline = nil
        opened = true
        try open(conversation)
    }

    var current: Model? {
        model.flatMap { models[$0] } ?? (model == nil ? models.values.first(where: \.isDefault) : nil)
    }

    private var tier: String { serviceTier == .fast && current?.fast == true ? "priority" : "default" }

    /// `hooks` are the other hooks Codex would run for this folder, by key, switched off; nil registers none of Shepherd's.
    private func threadParams(servers: CodexFrame, hooks: [String]?) -> CodexFrame {
        var features = Dictionary(uniqueKeysWithValues: CodexConfiguration.featuresOff.map { ($0, false) }
                                  + (configuration.memory ? [("memories", true)] : []))
        var config: CodexFrame = [
            // Untrusted, so the project's own Codex configuration, hooks, rules and AGENTS.md stay out.
            "projects": [configuration.cwd: ["trust_level": "untrusted"]],
            // `features.multi_agent` alone leaves subagents on for a model that declares its own version of them.
            "agents": ["enabled": false],
            "features": features,
            // Shepherd lists its own skills.
            "skills": ["include_instructions": false, "bundled": ["enabled": false]] as CodexFrame,
        ]
        if !servers.isEmpty { config["mcp_servers"] = servers }
        if let hooks, let command = configuration.hookCommand {
            var settings = ToolHookHarness.codex.settings(command)
            var state = Dictionary(uniqueKeysWithValues: hooks.map { ($0, ["enabled": false]) })
            // A config.toml in Codex's home can switch these off by key; the thread's own word wins over it.
            for key in ToolHookHarness.codex.codexKeys { state[key] = ["enabled": true] }
            settings["state"] = state
            config["hooks"] = settings
            // Set in place: `features` also carries what Settings ▸ Codex switched on.
            features["hooks"] = true
            config["features"] = features
            // An unreviewed hook is skipped, and these are Shepherd's alone: every other one is off above.
            config["bypass_hook_trust"] = true
        }
        config.merge(configuration.chosenConfig) { $1 }
        var params: CodexFrame = ["cwd": configuration.cwd, "sandbox": configuration.sandbox,
                                  "approvalPolicy": configuration.approvalPolicy, "approvalsReviewer": "user",
                                  "serviceTier": tier, "config": config]
        params["model"] = model
        if !configuration.instructions.isEmpty { params["developerInstructions"] = configuration.instructions }
        return params
    }

    /// Resumes `destination`'s Codex thread, or starts one. `replacing` is the `new_session` waiting for it, and `lost`
    /// that Codex no longer has a thread it was given something in.
    private func open(_ destination: CodexConversation, replacing: CodexFrame? = nil, lost: Bool = false) throws {
        guard configuration.hookCommand != nil else {
            return try open(destination, replacing: replacing, lost: lost, hooks: nil)
        }
        // Trusting Shepherd's hooks trusts every one Codex has, such as a hooks.json a command wrote in its home.
        try request("hooks/list", ["cwds": [configuration.cwd]]) { bridge, result, error in
            var keys: [String] = []
            for entry in result["data"] as? [CodexFrame] ?? [] {
                for hook in entry["hooks"] as? [CodexFrame] ?? [] where hook["isManaged"] as? Bool != true {
                    if let key = hook["key"] as? String { keys.append(key) }
                }
            }
            if error != nil {
                try bridge.notice("Codex couldn't list its hooks, so Shepherd's hooks before and after tools don't run in this thread.")
            }
            try bridge.open(destination, replacing: replacing, lost: lost, hooks: error == nil ? keys : nil)
        }
    }

    private func open(_ destination: CodexConversation, replacing: CodexFrame?, lost: Bool, hooks: [String]?,
                      retryQuote: String? = nil, refusedInjectionID: Int? = nil) throws {
        let binding = destination.binding
        guard binding.injecting != true || binding.unread?.isEmpty != false else {
            throw CodexFailure("Codex didn't confirm delivery of earlier messages. They are saved and won't be resent automatically.")
        }
        // A thread that may or may not have taken the earlier conversation is not trusted with it.
        let resume = lost || retryQuote != nil || binding.injecting == true ? nil : binding.threadID
        var servers: CodexFrame = configuration.mcpServers.mapValues { server in
            var server = server
            // With no approval prompts Codex refuses a tool that would need one; elsewhere its prompt reaches the person.
            if configuration.access == .full { server["default_tools_approval_mode"] = "approve" }
            return server
        }
        let previous = channel
        if configuration.hostTools {
            try relay.cancelAll()
            let fresh = try makeChannel()
            servers["shepherd"] = CodexTools.shepherd(try fresh.server())
            channel = fresh
        }
        var params = threadParams(servers: servers, hooks: hooks)
        if let resume {
            params["threadId"] = resume
            params["excludeTurns"] = true
        }
        let openKind: Pending.Kind = refusedInjectionID.map { .retryOpen(refusedID: $0, conversation: destination) } ?? .other
        try request(resume == nil ? "thread/start" : "thread/resume", params, kind: openKind, limit: Self.openLimit) { bridge, result, error in
            if let error {
                if error.detail.contains("required MCP servers failed to initialize") {
                    let text = "Codex couldn't start Shepherd's tools, so the thread didn't open. Retry it."
                    bridge.channel = previous
                    if let replacing { return try bridge.respond(replacing, error: text) }
                    throw CodexFailure(text)
                }
                if resume != nil, error.detail.contains("no rollout found") {
                    return try bridge.open(destination, replacing: replacing, lost: true)
                }
                if resume != nil, error.detail.contains("already has an active writer") {
                    let time = bridge.now()
                    let until = bridge.writerDeadline ?? time.addingTimeInterval(Self.writerWait)
                    bridge.writerDeadline = until
                    guard time < until else {
                        throw CodexFailure("This conversation is open in another Codex process. Close it, then retry.")
                    }
                    bridge.retry = (time.addingTimeInterval(0.25), { try $0.open(destination, replacing: replacing) })
                    return
                }
                bridge.channel = previous
                if let replacing { return try bridge.respond(replacing, error: "Could not start a new Codex session.") }
                throw CodexFailure(error.problem == .other
                    ? (resume == nil ? "Could not open Codex. Check sign-in and model access." : "Could not reopen this Codex conversation.")
                    : error.problem.message)
            }
            bridge.writerDeadline = nil
            guard let id = (result["thread"] as? CodexFrame)?["id"] as? String, !id.isEmpty,
                  resume == nil || resume == id else { throw CodexFailure(.incompatible) }
            let narrower = try bridge.compareAccess(result)
            if bridge.configuration.helper, let requested = bridge.model, let actual = result["model"] as? String, actual != requested {
                throw CodexFailure("Codex returned a different helper model. Do not retry.")
            }
            if bridge.model == nil { bridge.model = result["model"] as? String }
            var notices: [String] = []
            if narrower {
                notices.append("Codex is running this thread with less access than Shepherd asked for, as on a managed Mac. "
                    + (bridge.configuration.access == .full
                        ? "Shepherd still allows what Codex asks for; some actions may be refused."
                        : "It may ask before acting, or refuse."))
            }
            try bridge.adopt(destination, thread: id, resumed: resume != nil, lost: lost && binding.written == true,
                             replacing: replacing, notices: notices, hooks: hooks, retryQuote: retryQuote)
        }
    }

    /// Throws when Codex gave the thread more than was asked; true when it gave it less.
    private func compareAccess(_ result: CodexFrame) throws -> Bool {
        let sandbox = result["sandbox"] as? CodexFrame
        let type = sandbox?["type"] as? String
        func rank(_ type: String?) -> Int {
            switch type {
            case "readOnly": 0
            case "workspaceWrite": 1
            default: 2
            }
        }
        let asked = switch configuration.access {
        case .full: "dangerFullAccess"
        case .restricted: "workspaceWrite"
        case .readOnly: "readOnly"
        }
        let reviewer = result["approvalsReviewer"] as? String
        let broader = rank(type) > rank(asked)
            || configuration.access != .full && sandbox?["networkAccess"] as? Bool == true
            // Another reviewer would answer for the person.
            || configuration.approvalPolicy as? String == "on-request" && reviewer != nil && reviewer != "user"
        if broader { throw CodexFailure("Codex gave this thread more access than Shepherd asked for, so it was not started.") }
        return type != asked || !configuration.approvalPolicyIs(result["approvalPolicy"])
    }

    /// Gives Codex's thread what it lacks of the conversation, exactly once, then serves it.
    private func adopt(_ destination: CodexConversation, thread: String, resumed: Bool, lost: Bool,
                       replacing: CodexFrame?, notices: [String], hooks: [String]?, retryQuote: String?) throws {
        let binding = destination.binding
        let digest = CodexBinding.digest(configuration.instructions)
        // A thread's first handover is what was seeded; one that replaces another takes the whole conversation.
        let first = binding.threadID == nil && binding.injecting != true
        var handover = retryQuote ?? (resumed || first ? binding.pending : nil)
        let protected = binding.unread?.isEmpty == false
        if retryQuote == nil {
            if resumed, let later = handover {
                handover = try binding.unreadQuote + later
            } else if !resumed, handover == nil {
                handover = try protected ? destination.protectedQuote() : destination.transcript.quotedConversation()
            }
        }
        if let handover, let budget = binding.fallbackContextBytes,
           try handover.utf8.count + binding.attachmentBytes > budget + 256 {
            throw CodexFailure("Codex couldn't fit the pending conversation. It is saved. Retry with a larger context window.")
        }
        // Codex applies developer instructions to a first turn and after a compaction only.
        let changed = resumed && binding.written == true && binding.instructions != digest && !configuration.instructions.isEmpty
        var notices = notices
        if retryQuote != nil {
            notices.append("Codex rejected the earlier context. It received local excerpts instead. Full history is unchanged.")
        }
        if lost, handover != nil {
            notices.append("Codex couldn't find this conversation's saved history, so Shepherd handed it to a new one.")
        }
        let finish: (CodexBridge) throws -> Void = { bridge in
            try bridge.serve(destination, launchDue: changed ? bridge.configuration.instructions : nil,
                             replacing: replacing, notices: notices)
        }
        guard let handover else {
            guard binding.pending == nil, resumed || !protected else {
                throw CodexFailure("Codex couldn't reconstruct the pending handoff. Retry the thread.")
            }
            try destination.update {
                if !resumed { $0 = CodexBinding(threadID: thread, seeded: $0.seeded, fallbackContextBytes: $0.fallbackContextBytes) }
            }
            return try finish(self)
        }
        // Never resume a thread whose injection may have arrived without confirmation.
        try destination.update { $0.injecting = true }
        let content: [CodexFrame] = [["type": "input_text", "text": handover]] + binding.attachments
        let item: CodexFrame = ["type": "message", "role": "user", "content": content]
        let injectionID = nextID + 1
        try request("thread/inject_items", ["threadId": thread, "items": [item]], kind: .injection, limit: Self.openLimit) { bridge, _, error in
            guard error == nil else {
                // Only a validated pre-work refusal reaches this callback.
                try destination.update { $0.injecting = nil }
                if retryQuote == nil, error?.problem == .contextFull || error?.problem == .inputTooLarge,
                   let quote = try? (protected
                       ? destination.protectedQuote(smallerThan: handover.utf8.count)
                       : HarnessHistory.repacked(destination.transcript.lines, bytes: handover.utf8.count, resumed: resumed)) {
                    return try bridge.open(destination, replacing: replacing, lost: false, hooks: hooks,
                                           retryQuote: quote, refusedInjectionID: injectionID)
                }
                if let replacing { return try bridge.respond(replacing, error: "Could not start a new Codex session.") }
                throw CodexFailure("Codex couldn't take the earlier conversation. Retry the thread.")
            }
            try destination.update {
                if !resumed { $0 = CodexBinding(threadID: thread, seeded: $0.seeded, instructions: digest,
                                                  fallbackContextBytes: $0.fallbackContextBytes) }
                $0.written = true
                $0.pending = nil
                $0.injecting = nil
                $0.unread = nil
            }
            try finish(bridge)
        }
    }

    private func serve(_ destination: CodexConversation, launchDue: String?, replacing: CodexFrame?, notices: [String]) throws {
        conversation = destination
        self.launchDue = launchDue
        reports.removeAll()
        sentInstructions.removeAll()
        submissions.removeAll()
        returned.removeAll()
        said.removeAll()
        ended.removeAll()
        unopened.removeAll()
        stats = [:]
        spent = 0
        ready = true
        stoppedTurn = nil
        if let replacing {
            try withdrawQuestions()
            try respond(replacing, ["cancelled": false])
        }
        for call in destination.transcript.openCalls() {
            try finish(["role": "toolResult", "toolCallId": call.id, "toolName": call.name, "isError": true, "stopReason": "aborted",
                        "content": [["type": "text", "text": Self.unfinishedCall]], "timestamp": timestamp])
        }
        for text in notices { try notice(text) }
        for name in unsaidServers { try sayServerFailed(name) }
        unsaidServers.removeAll()
        let queued = waiting
        waiting.removeAll()
        for frame in queued { try receiveHost(frame) }
    }

    /// An MCP server of the person's that did not start: the thread goes on without it and says so once. Never Codex's
    /// error, which can carry a server's address or headers. Shepherd's own is required, so its failure stops the thread.
    func serverStatus(_ params: CodexFrame) throws {
        guard params["status"] as? String == "failed", let name = params["name"] as? String, name != "shepherd",
              failedServers.insert(name).inserted else { return }
        if ready { try sayServerFailed(name) } else { unsaidServers.append(name) }
    }

    private func sayServerFailed(_ name: String) throws {
        try notice("Codex couldn't start the MCP server \(Self.clip(name, 64)). The thread continues without it.")
    }

    // MARK: - The host's commands

    func receiveHost(_ frame: CodexFrame) throws {
        let type = frame["type"] as? String
        if type == "register_tools" {
            relay.register(frame["tools"] as? [CodexFrame] ?? [])
            try respond(frame)
            if !registered {
                registered = true
                try openWhenRegistered()
            }
            return
        }
        if type == "tool_response" {
            try relay.answer(frame)
            return try respond(frame)
        }
        if type?.hasSuffix("_gate_response") == true || type == "tool_result_response" {
            try gates.take(answer: frame)?(frame)
            return
        }
        guard ready else { waiting.append(frame); return }
        switch type {
        case "set_tool_gate", "set_input_gate", "set_settle_gate":
            _ = gates.enable(frame)
            try respond(frame)
        case "prompt":
            try withdrawLaterQuestions()
            try prompt(frame)
        case "custom_message": try customMessage(frame)
        case "set_instructions":
            guard let text = frame["text"] as? String else { return try respond(frame, error: "Missing instructions.") }
            instructions[frame["section"] as? String ?? ""] = text
            try respond(frame)
        case "get_state":
            var chosen: CodexFrame = ["provider": "openai", "serviceTiers": current?.fast == true
                ? [ServiceTier.standard.rawValue, ServiceTier.fast.rawValue] : [String]()]
            chosen["id"] = model
            var data: CodexFrame = ["sessionId": conversation.transcript.session, "sessionFile": conversation.transcript.file.path,
                                    "model": chosen, "isStreaming": turn != nil && compactionTurn == nil || settling != nil]
            if configuration.helper { data["serviceTier"] = (tier == "priority" ? ServiceTier.fast : .standard).rawValue }
            data["thinkingLevel"] = effort ?? current?.defaultEffort
            try respond(frame, data)
        case "get_messages": try respond(frame, conversation.transcript.page(frame))
        case "get_image":
            guard let hash = frame["sha256"] as? String, let image = conversation.image(sha256: hash) else {
                return try respond(frame, error: "That image is not in this thread.")
            }
            try respond(frame, ["mimeType": image.mimeType, "data": image.data])
        case "get_session_stats": try respond(frame, stats)
        case "register_commands":
            hostCommands = frame["commands"] as? [CodexFrame] ?? []
            try respond(frame)
        case "get_commands": try respond(frame, ["commands": hostCommands + MuseSkills(configuration.skillRoots).commands])
        case "refresh_skills": try respond(frame, ["changed": true])
        case "get_available_thinking_levels": try respond(frame, ["levels": current?.efforts ?? []])
        case "abort", "abort_retry": try abort(frame)
        case "clear_queue": try clearQueue(frame)
        case "set_session_name":
            guard let name = frame["name"] as? String, let threadID else { return try respond(frame, error: "Missing name.") }
            try request("thread/name/set", ["threadId": threadID, "name": name], expired: { try $0.respond(frame, error: CodexProblem.timedOut.message) }) {
                try $0.respond(frame, error: $2.map { _ in "Codex couldn't rename this session." })
            }
        case "set_model":
            guard frame["provider"] as? String == "openai", let id = frame["modelId"] as? String, !id.isEmpty,
                  models.isEmpty || models[id] != nil else { return try respond(frame, error: "Choose a Codex model.") }
            if model != id {
                model = id
                stats.removeValue(forKey: "contextUsage")
                try host(["type": "session_stats_changed"])
            }
            try respond(frame)
        case "set_thinking_level":
            guard let level = frame["level"] as? String, ThinkingLevel(rawValue: level) != nil else {
                return try respond(frame, error: "Unsupported Codex reasoning level.")
            }
            thinking = level
            try respond(frame)
        case "set_service_tier":
            guard let tier = (frame["tier"] as? String).flatMap(ServiceTier.init(rawValue:)) else {
                return try respond(frame, error: "Unsupported Codex speed.")
            }
            serviceTier = tier
            try respond(frame)
        case "extension_ui_response": try answer(frame)
        case "compact": try compact(frame)
        case "new_session":
            guard !busy, held.isEmpty else {
                return try respond(frame, error: "Stop the current turn first.")
            }
            let destination = try CodexConversation(home: configuration.historyHome,
                                                    session: UUID().uuidString.lowercased(), seed: nil)
            try open(destination, replacing: frame)
        default: try respond(frame, error: "Unsupported Codex command.")
        }
    }

    /// The effort to ask for: only one the model lists.
    private var effort: String? {
        thinking.flatMap { level in current?.efforts.contains(level) == true ? level : nil }
    }

    private var busy: Bool { turn != nil || starting || compactPending || gatedInput != nil || settling != nil }

    /// Set on the person's answer to a question Codex didn't wait on, which the host sent no request for.
    private static let answered = "shepherdAnswer"
    func sayAnswer(_ text: String) throws {
        try prompt(["type": "prompt", "message": text, "streamingBehavior": "steer", Self.answered: true])
    }

    private static func steers(_ frame: CodexFrame) -> Bool { frame["streamingBehavior"] as? String == "steer" }

    /// Set on a steer Codex refused: it goes once more as a turn of its own, and stays the host's steer until then.
    private static let ownTurn = "shepherdOwnTurn"
    /// Set on the turn a hook or a goal asked for, which belongs to the run that is still open.
    private static let carried = "shepherdCarriedOn"
    private static func steersNow(_ frame: CodexFrame) -> Bool { steers(frame) && frame[ownTurn] == nil }
    /// Set on a message the input gate has let through, which isn't asked about again.
    private static let passed = "shepherdPassedInput"
    private func asksHooks(_ frame: CodexFrame) -> Bool {
        frame["type"] as? String == "prompt" && gates.input && frame[Self.passed] == nil
    }
    /// A turn is running that takes a steer now.
    private var takesSteer: Bool { turn != nil && compactionTurn == nil && !starting }

    private func prompt(_ frame: CodexFrame) throws {
        for image in frame["images"] as? [CodexFrame] ?? [] {
            guard image["mimeType"] is String, image["data"] is String else { return try respond(frame, error: "Invalid image.") }
        }
        if Self.steersNow(frame), takesSteer, gatedInput == nil { return try steerPastHooks(frame) }
        if busy { return held.append(frame) }
        try submit(frame)
    }

    /// Starts a turn for a message, holding the person's own for the input gate first. False when there was nothing to
    /// send, so the next held one can go.
    @discardableResult
    private func submit(_ frame: CodexFrame) throws -> Bool {
        guard asksHooks(frame) else { return try start(frame) }
        try askHooks(frame, steering: false)
        return true
    }

    private func steerPastHooks(_ frame: CodexFrame) throws {
        if asksHooks(frame) { try askHooks(frame, steering: true) } else { try steer(frame) }
    }

    private func askHooks(_ frame: CodexFrame, steering: Bool) throws {
        let (id, request) = gates.ask("input_gate", ["text": frame["message"] as? String ?? "", "isStreaming": steering], now: now()) {
            [unowned self] answer in
            gatedInput = nil
            // The message still runs, as the person sent it, and the thread says its hooks added nothing.
            let rows = answer["timedOut"] as? Bool == true ? [gates.timeoutNote("before this message ran")]
                : answer["messages"] as? [CodexFrame] ?? []
            if answer["action"] as? String == "handled" {
                // A blocked steer leaves the run it was meant for as it is.
                if !steering { try host(["type": "agent_start"]) }
                try say(rows)
                if !steering {
                    try host(["type": "agent_end"])
                    try host(["type": "agent_settled"])
                }
                try respond(frame)
                try flushSteers()
                return try drain()
            }
            try say(rows)
            keepForModel(rows)
            var passed = frame
            passed[Self.passed] = true
            // The run may have moved on while the hooks ran: a steer then waits, or opens a turn of its own.
            if steering, takesSteer {
                try steer(passed)
            } else if steering, busy {
                return held.insert(passed, at: 0)
            } else if try start(passed) {
                return
            }
            try flushSteers()
            try drain()
        }
        gatedInput = id
        try host(request)
    }

    /// The host's rows, in the thread.
    private func say(_ rows: [CodexFrame]) throws {
        for row in rows {
            var message = row
            message["role"] = "custom"
            message["timestamp"] = timestamp
            try finish(message)
        }
    }

    /// Rows the model reads with whatever it is sent next.
    private func keepForModel(_ rows: [CodexFrame]) {
        reports += AdapterGates.contextText(rows).map { Self.reportHeader + $0 }
    }

    /// Asks whether the run may end; a completed one a hook or the goal sends back goes on in another turn. `stopped`:
    /// Stop was pressed, so one that completed first is not sent back.
    func askSettle(stop: String?, error: String?, stopped: Bool = false) throws {
        let outcome = stop == nil ? stopped ? "aborted" : "completed" : stop == "aborted" ? "aborted" : "error"
        let (id, request) = gates.ask("settle_gate", ["outcome": outcome, "tokens": spent], now: now()) { [unowned self] answer in
            settling = nil
            let timedOut = answer["timedOut"] as? Bool == true
            let rows = timedOut ? [gates.timeoutNote("before the turn ended")] : answer["messages"] as? [CodexFrame] ?? []
            try say(rows)
            let back = AdapterGates.contextText(rows.filter { !AdapterGates.isHelperReport($0) }).joined(separator: "\n")
            if outcome == "completed", answer["continue"] as? Bool == true, !back.isEmpty {
                keepForModel(rows.filter(AdapterGates.isHelperReport))
                if try start(["type": "custom_message", "message": back, Self.carried: true]) { return }
            } else {
                keepForModel(rows)
            }
            try endRun(stop: stop, error: error)
            try drain()
        }
        spent = 0
        settling = (id, stop, error)
        try host(request)
    }

    /// What a message says, its picked skills written into it (`MuseSkills.expand`): Codex's own skills are off.
    private func words(_ frame: CodexFrame) throws -> String {
        let message = frame["message"] as? String ?? ""
        guard frame["type"] as? String == "prompt", frame["workerReport"] as? Bool != true, !configuration.skillRoots.isEmpty,
              message.contains("$") || message.contains("/skill:") else { return message }
        do { return try MuseSkills(configuration.skillRoots).expand(message)?.transcript ?? message }
        catch { throw CodexFailure((error as? MuseFailure)?.message ?? "Could not prepare the selected skill.") }
    }

    /// A report has nothing of its own to send once an earlier message took it.
    private func input(for frame: CodexFrame, message: String) -> (input: [CodexFrame], taken: Taken)? {
        if frame["type"] as? String == "custom_message", frame[Self.carried] == nil, reports.isEmpty { return nil }
        func text(_ value: String) -> CodexFrame { ["type": "text", "text": value, "text_elements": [Any]()] }
        let due = instructions.filter { !$0.value.isEmpty && sentInstructions[$0.key] != $0.value }
        var input: [CodexFrame] = []
        if let launchDue { input.append(text(Self.instructionsHeader + launchDue)) }
        for (_, value) in due.sorted(by: { $0.key < $1.key }) { input.append(text(Self.instructionsHeader + value)) }
        input += reports.map(text)
        func image(_ image: CodexBinding.Message.Image) -> CodexFrame {
            ["type": "image", "url": "data:\(image.mimeType);base64,\(image.data)"]
        }
        let carried = submissions.flatMap(\.taken.unread)
        let unread = (conversation.binding.unread ?? []).filter { !carried.contains($0.id) }
        for earlier in unread {
            input.append(text(Self.unreadHeader + earlier.text))
            input += earlier.images.map(image)
        }
        if !message.isEmpty { input.append(text(message)) }
        input += Self.images(frame).map(image)
        guard !input.isEmpty else { return nil }
        let taken = Taken(reports: reports, sections: Array(due.keys), launch: launchDue, unread: unread.map(\.id))
        reports.removeAll()
        sentInstructions.merge(due) { _, new in new }
        launchDue = nil
        return (input, taken)
    }

    private static func images(_ frame: CodexFrame) -> [CodexBinding.Message.Image] {
        (frame["images"] as? [CodexFrame] ?? []).compactMap { image in
            guard let mime = image["mimeType"] as? String, let data = image["data"] as? String else { return nil }
            return .init(mimeType: mime, data: data)
        }
    }

    /// Codex never read it, so what went with it goes with the next message.
    @discardableResult
    private func putBack(_ id: String) -> Submission? {
        guard let index = submissions.firstIndex(where: { $0.id == id }) else { return nil }
        let submission = submissions.remove(at: index)
        reports.insert(contentsOf: submission.taken.reports, at: 0)
        for section in submission.taken.sections { sentInstructions.removeValue(forKey: section) }
        if let launch = submission.taken.launch { launchDue = launch }
        return submission
    }

    /// Codex took a steer. The host learns its text before the answer, or it takes an answered steer for one already read.
    private func accepted(_ id: String) throws {
        guard let index = submissions.firstIndex(where: { $0.id == id && $0.state == .sent }) else { return }
        submissions[index].state = .accepted
        try sayQueue()
    }

    /// The message that opens a turn has its turn: Codex answered, or the turn ended ahead of its answer.
    func opened(_ turn: String) {
        guard let index = submissions.firstIndex(where: { !$0.steers && $0.turn == nil }) else { return }
        submissions[index].turn = turn
        submissions[index].state = .accepted
    }

    /// Codex recorded a message, and has what went with it. Nil for one that isn't ours, or was read before.
    func read(_ id: String) throws -> Submission? {
        guard let sent = submissions.first(where: { $0.id == id && ($0.turn == nil || $0.turn == turn) }) else { return nil }
        // Its item can come ahead of its answer.
        if sent.steers { try accepted(id) }
        submissions.removeAll { $0.id == id }
        try sayQueue()
        let digest = launchDue == nil ? CodexBinding.digest(configuration.instructions) : nil
        try conversation.update {
            if let digest { $0.instructions = digest }
            let left = ($0.unread ?? []).filter { !sent.taken.unread.contains($0.id) }
            $0.unread = left.isEmpty ? nil : left
        }
        return sent
    }

    /// Return unread steers once. The host let the opening go, so archive it for the next message.
    func unread(by turn: String) throws {
        // One still unanswered is settled by its answer.
        let over = submissions.filter { $0.turn == turn && $0.state != .sent }
        // Last first, so what each puts back keeps its order.
        for submission in over.reversed() { putBack(submission.id) }
        // An unconfirmed one was reported as failed, so the host has it already.
        returned += over.filter { $0.steers && $0.state == .accepted && !$0.isReport }.map(\.text)
        try sayQueue()
        if let opening = over.first(where: { !$0.steers }) {
            try sayUser(opening, unread: true)
        }
    }

    /// `queue_update`: the steers the host must not take as read, by the text their user messages will carry.
    private func sayQueue() throws {
        let holds = returned + submissions.filter { $0.steers && $0.state == .accepted && !$0.isReport }.map(\.text)
        guard holds != said else { return }
        said = holds
        try host(["type": "queue_update", "steering": holds, "followUp": [String]()])
    }

    /// False when there was nothing to send, so the next held one can go.
    @discardableResult
    private func start(_ frame: CodexFrame) throws -> Bool {
        let message: String
        do { message = try words(frame) }
        catch {
            try respond(frame, error: (error as? CodexFailure)?.message)
            return false
        }
        guard let threadID, let made = input(for: frame, message: message) else {
            try respond(frame)
            return false
        }
        let (input, taken) = made
        let id = UUID().uuidString.lowercased()
        var params: CodexFrame = ["threadId": threadID, "clientUserMessageId": id, "input": input, "serviceTier": tier]
        params["model"] = model
        params["effort"] = effort
        submissions.append(Submission(id: id, frame: submission(frame, message: message), taken: taken, steers: false))
        starting = true
        startingID = id
        let turnKind: Pending.Kind = taken.unread.isEmpty ? .other : .unreadTurn(submissionID: id)
        try request("turn/start", params, kind: turnKind, limit: Self.openLimit) { bridge, result, error in
            // A turn that ended ahead of this answer may have sent the run back already: what is open now is that one's.
            let overtaken = bridge.startingID != id
            if !overtaken { bridge.starting = false }
            let turn = (result["turn"] as? CodexFrame)?["id"] as? String
            if error == nil, turn?.isEmpty != false {
                if !taken.unread.isEmpty {
                    bridge.submissions.removeAll { $0.id == id }
                    try? bridge.conversation.update { $0.injecting = true }
                    throw CodexFailure(.unreadable)
                }
            }
            guard error == nil, let turn, !turn.isEmpty else {
                bridge.putBack(id)
                try bridge.respond(frame, error: error?.problem.message ?? CodexProblem.other.message)
                try bridge.answerStops()
                if error?.problem == .signedOut { throw CodexFailure(.signedOut) }
                if frame[Self.carried] != nil {
                    // The run it was to carry on is over: its goal stops on the person.
                    return try bridge.askSettle(stop: "error", error: error?.problem.message ?? CodexProblem.other.message)
                }
                return try bridge.drain()
            }
            if !overtaken { bridge.opened(turn) }
            try bridge.conversation.update { $0.written = true }
            try bridge.respond(frame)
            let unopened = bridge.unopened.removeValue(forKey: turn)
            if overtaken { return }
            // It may have finished before this answer.
            if bridge.ended.contains(turn) {
                try bridge.unread(by: turn)
                try bridge.answerStops()
                // `turnCompleted` ended the run, or asked whether it may, unless the turn never opened here.
                if frame[Self.carried] != nil, let unopened { return try bridge.settle(unopened, turn: turn) }
                return try bridge.drain()
            }
            bridge.turn = turn
            try bridge.begin()
            try bridge.sendStops()
            try bridge.flushSteers()
        }
        return true
    }

    private func steer(_ frame: CodexFrame) throws {
        let message: String
        do { message = try words(frame) }
        catch { return try respond(frame, error: (error as? CodexFailure)?.message) }
        guard let threadID, let turn, let made = input(for: frame, message: message) else { return try respond(frame) }
        let (input, taken) = made
        let id = UUID().uuidString.lowercased()
        submissions.append(Submission(id: id, frame: submission(frame, message: message), taken: taken, steers: true, turn: turn))
        let params: CodexFrame = ["threadId": threadID, "expectedTurnId": turn, "clientUserMessageId": id, "input": input]
        let steerKind: Pending.Kind = taken.unread.isEmpty ? .other : .unreadTurn(submissionID: id)
        // Past the limit it may have arrived, so it is reported and never sent again.
        try request("turn/steer", params, kind: steerKind, expired: { bridge in
            if let index = bridge.submissions.firstIndex(where: { $0.id == id }) {
                bridge.submissions[index].state = .unconfirmed
                if bridge.hasEnded(turn) { bridge.putBack(id) }
            }
            try bridge.respond(frame, error: "Codex didn't confirm the message. Check the thread before sending it again.")
        }) { bridge, _, error in
            guard let error else {
                try bridge.accepted(id)
                if bridge.hasEnded(turn) { try bridge.unread(by: turn) }
                return try bridge.respond(frame)
            }
            bridge.putBack(id)
            guard CodexProblem.refusesSteering(error) else { return try bridge.respond(frame, error: error.problem.message) }
            // The turn was stopped under it: sending it now would start another.
            if turn == bridge.stoppedTurn {
                return try bridge.respond(frame, error: "The turn stopped before Codex took the message.")
            }
            // Certainly not taken: it goes once more, as an ordinary message.
            var again = frame
            again[Self.ownTurn] = true
            try bridge.prompt(again)
        }
    }

    /// What the thread saves for a message: its picked skills as written into it.
    private func submission(_ frame: CodexFrame, message: String) -> CodexFrame {
        var submission = frame
        if frame["message"] != nil { submission["message"] = message }
        return submission
    }

    private func flushSteers() throws {
        // One at a time past the hooks, in the order they came.
        while takesSteer, gatedInput == nil, let index = held.firstIndex(where: Self.steersNow) {
            try steerPastHooks(held.remove(at: index))
        }
    }

    /// Sends the oldest held message once nothing runs.
    func drain() throws {
        while ready, !busy, !held.isEmpty {
            if try submit(held.removeFirst()) { return }
        }
    }

    private func abort(_ frame: CodexFrame) throws {
        try withdrawQuestions()
        try relay.cancelAll(answerPeer: true)
        try stopToolHooks()
        // Stopped while the run waited to end: it ends as stopped, and a late answer to the first gate counts for nothing.
        if let waiting = settling {
            _ = gates.take(waiting.gate)
            settling = nil
            try respond(frame)
            return try gates.settle ? askSettle(stop: "aborted", error: nil) : endRun(stop: "aborted", error: nil)
        }
        if turn != nil {
            stops.append(frame)
            return try sendStops()
        }
        // No turn id yet: interrupt when there is one.
        if starting || compactPending { return stops.append(frame) }
        try respond(frame)
    }

    func sendStops() throws {
        guard let threadID, let turn, !stops.isEmpty else { return }
        let frames = stops
        stops.removeAll()
        stoppedTurn = turn
        try request("turn/interrupt", ["threadId": threadID, "turnId": turn], expired: { bridge in
            for frame in frames { try bridge.respond(frame, error: "Codex didn't confirm that it stopped.") }
        }) { bridge, _, error in
            let stopped = error.map { $0.detail.contains("no active turn") } ?? true
            for frame in frames { try bridge.respond(frame, error: stopped ? nil : "Codex couldn't stop the turn.") }
        }
    }

    func answerStops() throws {
        let frames = stops
        stops.removeAll()
        for frame in frames { try respond(frame) }
    }

    func markEnded(_ id: String) { ended.insert(id) }
    func hasEnded(_ id: String) -> Bool { ended.contains(id) }

    /// What Codex will never read goes back to the host, once: what is held here, and steers an ended turn left unread.
    /// Not one a running turn has taken, which it may still read. The answer first, so it still holds the messages' records.
    private func clearQueue(_ frame: CodexFrame) throws {
        let frames = held, unread = returned
        held.removeAll()
        returned.removeAll()
        let back = AdapterGates.reclaimed(frames)
        try respond(frame, ["steering": unread + back.steering, "followUp": back.followUp])
        try sayQueue()
        for frame in frames { try respond(frame) }
    }

    /// Codex keeps a command running past an interrupted turn. Each this turn left running is ended by its own id, so one an
    /// earlier turn put in the background goes on.
    func endCommands() throws {
        guard let threadID else { return }
        let failed = "Codex couldn't end a command. It may still be running."
        for process in calls.compactMap({ commands[$0.id] }) {
            try request("thread/backgroundTerminals/terminate", ["threadId": threadID, "processId": process],
                        expired: { try $0.notice(failed) }) { bridge, _, error in
                if error != nil { try bridge.notice(failed) }
            }
        }
    }

    /// As `MuseBridge`: a report that asks for nothing waits for the next message; one that triggers is a message of
    /// its own, never the person's words.
    private func customMessage(_ frame: CodexFrame) throws {
        guard let content = frame["content"] as? String else { return try respond(frame, error: "Missing report.") }
        var message: CodexFrame = ["role": "custom", "content": content, "display": frame["display"] as? Bool ?? false,
                                   "timestamp": timestamp]
        message["customType"] = frame["customType"]
        message["details"] = frame["details"]
        try finish(message)
        // A row for the thread alone (`KestrelRow.context`) is not the model's, now or with the next prompt.
        if frame["context"] as? Bool == false { return try respond(frame) }
        reports.append(Self.reportHeader + content)
        let delivery = frame["deliverAs"] as? String ?? "steer"
        guard delivery != "context",
              frame["triggerTurn"] as? Bool == true || ((turn != nil || starting) && delivery == "steer") else {
            return try respond(frame)
        }
        var submission = frame
        submission["streamingBehavior"] = delivery
        try prompt(submission)
    }

    private func compact(_ frame: CodexFrame) throws {
        guard frame["customInstructions"] == nil else {
            return try respond(frame, error: "Codex doesn't support custom compaction instructions.")
        }
        guard let threadID, !busy else { return try respond(frame, error: "Compact once the agent has stopped.") }
        compactPending = true
        try request("thread/compact/start", ["threadId": threadID], expired: { bridge in
            bridge.compactPending = false
            try bridge.respond(frame, error: CodexProblem.timedOut.message)
            try bridge.answerStops()
            try bridge.drain()
        }) { bridge, _, error in
            if let error {
                bridge.compactPending = false
                try bridge.respond(frame, error: error.problem.message)
                try bridge.answerStops()
                return try bridge.drain()
            }
            try bridge.respond(frame)
        }
    }

    // MARK: - Shutdown

    /// Best effort: the child is closed next either way.
    func interruptForShutdown() {
        defer {
            channel?.cleanup()
            channel = nil
        }
        guard let threadID, let turn else { return }
        nextID += 1
        try? server(["id": nextID, "method": "turn/interrupt", "params": ["threadId": threadID, "turnId": turn]])
    }
}

extension CodexProblem {
    /// Codex says it did not take a steer: no turn to take it, or one that takes none.
    static func refusesSteering(_ error: CodexError) -> Bool {
        (error.info as? CodexFrame)?["activeTurnNotSteerable"] != nil
            || ["no active turn to steer", "expected active turn id", "cannot steer a"].contains { error.detail.contains($0) }
    }
}
