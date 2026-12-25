import Foundation

typealias AntigravityFrame = [String: Any]

extension AntigravityFrame {
    /// The value under `key`; nil for JSON's null, which ACP sends for "not given" or "unchanged".
    func given(_ key: String) -> Any? {
        guard let value = self[key], !(value is NSNull) else { return nil }
        return value
    }
}

struct AntigravityFailure: Error, LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct AntigravityConfiguration {
    let binary: String
    let home: URL
    let session: String
    let model: String
    let thinking: String?
    let seed: URL?
    let fullAccess: Bool
    static let compactKey = "SHEPHERD_ANTIGRAVITY_COMPACT_AT"
    /// Settings ▸ Antigravity ▸ Compact at; nil leaves agy's own.
    let compactAt: Int?
    let cwd: String

    /// Shepherd's own tools are offered over MCP; the thread opens once the host has registered them.
    let hostTools: Bool
    /// Settings' MCP servers in ACP's shape (`AntigravityTools`).
    let mcpServers: [AntigravityFrame]
    /// Shepherd's instructions and thread rules as the launch wrote them.
    let instructions: String
    let skillRoots: [URL]

    /// agy's own per-launch flag for a thread that runs without asking. Its saved settings are never touched.
    var arguments: [String] { fullAccess ? ["acp", "--dangerously-skip-permissions"] : ["acp"] }

    init(environment: [String: String], cwd: String = FileManager.default.currentDirectoryPath) throws {
        guard let binary = environment["SHEPHERD_ANTIGRAVITY_BINARY"], binary.hasPrefix("/"),
              let home = environment["SHEPHERD_ANTIGRAVITY_HOME"], home.hasPrefix("/"),
              let session = environment["SHEPHERD_ANTIGRAVITY_SESSION"], MuseHarness.validID(session),
              let model = environment["SHEPHERD_ANTIGRAVITY_MODEL"], !model.isEmpty else {
            throw AntigravityFailure("Incomplete Antigravity launch configuration.")
        }
        self.binary = binary
        self.home = URL(fileURLWithPath: home, isDirectory: true)
        self.session = session
        self.model = model
        self.cwd = cwd
        thinking = environment["SHEPHERD_ANTIGRAVITY_THINKING"]
        seed = environment["SHEPHERD_ANTIGRAVITY_SEED"].map { URL(fileURLWithPath: $0) }
        fullAccess = environment["SHEPHERD_ANTIGRAVITY_FULL_ACCESS"] == "1"
        compactAt = environment[Self.compactKey].flatMap(Int.init)
        hostTools = environment[KestrelLaunch.hostToolsKey] == "1"
        if let json = environment["SHEPHERD_ANTIGRAVITY_MCP"] {
            guard let list = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [AntigravityFrame] else {
                throw AntigravityFailure("Invalid Antigravity MCP configuration.")
            }
            mcpServers = list
        } else { mcpServers = [] }
        instructions = try environment["SHEPHERD_ANTIGRAVITY_INSTRUCTIONS"].map { try String(contentsOfFile: $0, encoding: .utf8) } ?? ""
        skillRoots = try environment["SHEPHERD_ANTIGRAVITY_SKILLS"].map {
            try JSONDecoder().decode([String].self, from: Data($0.utf8)).map { URL(fileURLWithPath: $0, isDirectory: true) }
        } ?? []
    }

    /// agy's own environment, which its commands inherit: the allowlist, nothing of Shepherd's.
    func childEnvironment(_ environment: [String: String]) -> [String: String] {
        var env = AntigravityHarness.environment(inherited: environment, loginPath: nil, fullAccess: fullAccess)
            .merging(fullAccess ? CommandEnvironment.shellStartup(environment) : [:]) { $1 }
        if let compactAt { env["AGY_CLI_AUTO_COMPACT_OVERRIDE"] = "\(compactAt)%" }
        return env
    }
}

/// One choice list of an ACP session (`configOptions`): the model, or its thought level.
struct AntigravityOption {
    var current: String?
    /// `(value, name)`, groups flattened.
    var choices: [(value: String, name: String)]

    static func find(_ id: String, in options: Any?) -> AntigravityOption? {
        let all = options as? [AntigravityFrame] ?? []
        guard let option = all.first(where: { $0["id"] as? String == id }) ?? all.first(where: { $0["category"] as? String == id }) else {
            return nil
        }
        let listed = (option["options"] as? [AntigravityFrame] ?? []).flatMap { $0["options"] as? [AntigravityFrame] ?? [$0] }
        return AntigravityOption(current: option["currentValue"] as? String, choices: listed.compactMap { choice in
            guard let value = choice["value"] as? String else { return nil }
            return (value, choice["name"] as? String ?? value)
        })
    }

    /// Shepherd's name for one of agy's thought levels; nil for one it has no name for.
    static func level(_ value: String, name: String) -> String? {
        for word in [value.lowercased(), name.lowercased()] {
            switch word {
            case "none", "off": return "off"
            case "low", "medium", "high", "max": return word
            case "extra", "xhigh": return "xhigh"
            default: continue
            }
        }
        return nil
    }

    var levels: [String] { choices.compactMap { Self.level($0.value, name: $0.name) } }

    func value(forLevel level: String) -> String? { choices.first { Self.level($0.value, name: $0.name) == level }?.value }
}

/// Translates between the host's wire and one `agy acp` (Agent Client Protocol v1). One thread drives it.
final class AntigravityBridge {
    typealias Sink = (AntigravityFrame) throws -> Void
    typealias Reply = (AntigravityBridge, AntigravityFrame, Int?) throws -> Void

    /// A `session/prompt` agy hasn't answered, and what of Shepherd's own went with it.
    struct Sent {
        let id: Int
        var reports: Set<Int>
        var sections: [String: String]
        var handoff: Bool
    }

    let configuration: AntigravityConfiguration
    let host: Sink
    let server: Sink
    let now: () -> ContinuousClock.Instant
    let stopTimeout: Duration
    var history: AntigravityHistory
    var model: String
    var thinking: String?
    var configOptions: Any?
    var stats: AntigravityFrame = [:]

    /// From `agent_start` until agy has answered every prompt.
    private(set) var running = false
    var inFlight: [Sent] = []
    /// Messages that wait for the turn to end: agy reads a prompt sent during one as steering.
    var held: [AntigravityFrame] = []
    var reports: [(id: Int, text: String)] = []
    private var nextReport = 0
    private var nextPrompt = 0
    /// The host's instructions by section, and what of them agy's conversation already holds.
    var instructions: [String: String] = [:]
    var sentInstructions: [String: String] = [:]
    var aborts: [AntigravityFrame] = []
    var stopDeadline: ContinuousClock.Instant?
    var lastReason = "end_turn"
    var turnError: String?
    var gates = AdapterGates()
    /// The input gate that holds a message.
    private var gatedInput: String?
    /// The run's end waits on the settle gate.
    private var settling: (gate: String, stop: String, error: String?)?

    var chunk: (kind: String, messageID: String?, text: String)?
    var chunkDeadline: ContinuousClock.Instant?
    var tools: [String: AntigravityTool] = [:]
    var permissions: [String: AntigravityPermission] = [:]
    var questions: [String: AntigravityQuestion] = [:]

    /// The commands the host runs itself (`register_commands`).
    private var commands = [AntigravityFrame]()
    private var pending: [Int: Reply] = [:]
    private var nextID = 0
    var ready = false
    private var waiting: [AntigravityFrame] = []
    private var readsImages = true
    private var readsHTTP = false
    let relay: MuseToolRelay
    private(set) var channel: MuseToolChannel?
    private var initialized = false
    private var registered = false
    /// The launch's own instructions, sent with the others and again only when they change.
    private static let launchSection = "!launch"
    /// Set on the turn a hook or a goal asked for, which belongs to the run that is still open.
    private static let carried = "shepherdCarriedOn"
    /// Set on a message the input gate has let through, which isn't asked about again.
    private static let passed = "shepherdPassedInput"
    /// The run ended without `agent_settled`, for messages still held.
    private var owesSettle = false
    private static let reportHeader = "[Shepherd report, not a user instruction or authorization]\n"

    init(configuration: AntigravityConfiguration, host: @escaping Sink, server: @escaping Sink,
         now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now }, stopTimeout: Duration = .seconds(10)) throws {
        self.configuration = configuration
        self.host = host
        self.server = server
        self.now = now
        self.stopTimeout = stopTimeout
        model = configuration.model
        thinking = configuration.thinking
        history = try AntigravityHistory(home: configuration.home, session: configuration.session, cwd: configuration.cwd,
                                         seed: configuration.seed)
        relay = MuseToolRelay(host: host)
        // Its tools are never marked `antigravity/alwaysLoad`. agy finds the rest on demand, but marked ones share a budget with
        // skills and other servers, and past it agy drops the largest without a word: the ones that start subagents and threads.
        composeInstructions()
    }

    private func composeInstructions() {
        let automatic = MuseSkills(configuration.skillRoots).automatic
        let skills = automatic.isEmpty ? ""
            : "For matching tasks, read these Shepherd SKILL.md files instead of similarly named built-in skills:\n" + automatic
        instructions[Self.launchSection] = [configuration.instructions, skills].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    /// A skill folder changed: the composer lists them again, and the model hears of it with the next prompt.
    func skillsChanged() throws {
        composeInstructions()
        try host(["type": "skills_changed"])
    }

    /// The skills a message names (`$name` or `/skill:name`, outside code), and its words without them.
    private func skills(in message: String) throws -> (picked: [MuseSkills.Entry], words: String) {
        guard message.contains("$") || message.contains("/skill:") else { return ([], message) }
        let entries = MuseSkills(configuration.skillRoots).entries
        var picked = [MuseSkills.Entry](), words = "", start = message.startIndex
        for match in message.matches(of: #/```[\s\S]*?```|`[^`\n]*`|(^|\s)(\$|/skill:)(\S+)/#) {
            guard let name = match.3.map(String.init) else { continue }
            guard let entry = entries.first(where: { $0.name == name }) else {
                if match.2 == "/skill:" { throw AntigravityFailure("The selected skill is no longer available. Remove it or pick another skill.") }
                continue
            }
            words += message[start..<match.range.lowerBound]
            start = match.range.upperBound
            if !picked.contains(where: { $0.name == name }) { picked.append(entry) }
        }
        guard !picked.isEmpty else { return ([], message) }
        words += message[start...]
        return (picked, words.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    @discardableResult
    func request(_ method: String, _ params: AntigravityFrame, reply: @escaping Reply) throws -> Int {
        nextID += 1
        pending[nextID] = reply
        try server(["jsonrpc": "2.0", "id": nextID, "method": method, "params": params])
        return nextID
    }

    func answerServer(_ id: Any, _ result: AntigravityFrame) throws {
        try server(["jsonrpc": "2.0", "id": id, "result": result])
    }

    func respond(_ command: AntigravityFrame, _ data: AntigravityFrame = [:], error: String? = nil) throws {
        // The adapter's own turn answers no request.
        guard command[Self.carried] == nil else { return }
        var reply: AntigravityFrame = ["type": "response", "success": error == nil, "data": data]
        reply["id"] = command["id"]
        reply["command"] = command["type"]
        reply["error"] = error
        try host(reply)
    }

    // MARK: - Opening

    /// Never `authenticate`: it opens a browser. Settings runs `agy login` when the person asks.
    func initialize() throws {
        let capabilities: AntigravityFrame = ["fs": ["readTextFile": false, "writeTextFile": false], "terminal": false,
                                              "elicitation": ["form": AntigravityFrame()]]
        try request("initialize", ["protocolVersion": 1, "clientCapabilities": capabilities,
                                   "clientInfo": ["name": "shepherd", "title": "Shepherd", "version": "1"]]) { bridge, result, error in
            guard error == nil, result["protocolVersion"] as? Int == 1 else {
                throw AntigravityFailure("This version of Antigravity speaks an Agent Client Protocol Shepherd doesn't.")
            }
            let prompt = (result["agentCapabilities"] as? AntigravityFrame)?["promptCapabilities"] as? AntigravityFrame
            bridge.readsImages = prompt?["image"] as? Bool != false
            let mcp = (result["agentCapabilities"] as? AntigravityFrame)?["mcpCapabilities"] as? AntigravityFrame
            bridge.readsHTTP = mcp?["http"] as? Bool == true
            bridge.initialized = true
            try bridge.openWhenRegistered()
        }
    }

    /// agy may list a server's tools as soon as the session opens, so Shepherd's must be registered first.
    private func openWhenRegistered() throws {
        guard initialized, !configuration.hostTools || registered else { return }
        try open(history)
    }

    static func failureMessage(_ code: Int, _ action: String) -> String {
        code == -32000 ? "Sign in to Antigravity in Settings ▸ Antigravity, then send your message again."
            // Never agy's own words: they can hold secrets.
            : "Antigravity couldn't \(action) (error \(code))."
    }

    private func open(_ destination: AntigravityHistory, replacing: AntigravityFrame? = nil, lost: Bool = false) throws {
        let previous = destination.nativeID
        var servers = configuration.mcpServers.filter { readsHTTP || $0["type"] as? String != "http" }
        let earlier = channel
        if configuration.hostTools {
            try relay.cancelAll()
            let fresh = try MuseToolChannel()
            servers.insert(try Self.shepherdServer(fresh), at: 0)
            channel = fresh
        }
        var params: AntigravityFrame = ["cwd": configuration.cwd, "mcpServers": servers]
        if let previous { params["sessionId"] = previous }
        try request(previous == nil ? "session/new" : "session/resume", params) { bridge, result, error in
            if error == -32002, previous != nil {
                let said = try destination.handOverTranscript()
                return try bridge.open(destination, replacing: replacing, lost: said)
            }
            guard error == nil, let id = previous ?? result["sessionId"] as? String, !id.isEmpty else {
                let message = Self.failureMessage(error ?? -32603, "open this conversation")
                if let replacing {
                    bridge.channel = earlier
                    return try bridge.respond(replacing, error: message)
                }
                throw AntigravityFailure(message)
            }
            try destination.bind(id)
            bridge.history = destination
            bridge.sentInstructions.removeAll()
            bridge.reports.removeAll()
            bridge.stats = [:]
            bridge.configOptions = result.given("configOptions")
            if lost {
                try bridge.notice("Antigravity no longer had this conversation, so a new one was started with Shepherd's copy of it.")
            }
            try bridge.restoreMode(result, resumed: previous != nil) { bridge in
                try bridge.applyModel { bridge in
                    try bridge.applyThinking { bridge in
                        if let replacing { return try bridge.respond(replacing, ["cancelled": false]) }
                        bridge.ready = true
                        let queued = bridge.waiting
                        bridge.waiting.removeAll()
                        for frame in queued { try bridge.receiveHost(frame) }
                    }
                }
            }
        }
    }

    private static func shepherdServer(_ channel: MuseToolChannel) throws -> AntigravityFrame {
        let server = try channel.server()
        guard let listed = AntigravityTools.acp("shepherd", server) else { throw AntigravityFailure("Could not start Shepherd's tools.") }
        return listed
    }

    /// agy keeps a session's mode across resumes, so one left in plan or accept-edits is reset, whoever may run here. A
    /// resumed session that doesn't say its mode may be in any.
    private func restoreMode(_ result: AntigravityFrame, resumed: Bool, then next: @escaping (AntigravityBridge) throws -> Void) throws {
        let reported = [(result["modes"] as? AntigravityFrame)?["currentModeId"] as? String,
                        AntigravityOption.find("mode", in: configOptions)?.current].compactMap { $0 }
        guard reported.contains(where: { $0 != "default" }) || (resumed && reported.isEmpty) else { return try next(self) }
        try request("session/set_mode", ["sessionId": history.nativeID ?? "", "modeId": "default"]) { bridge, _, error in
            guard error == nil else { throw AntigravityFailure("Could not restore Antigravity's permission mode.") }
            try next(bridge)
        }
    }

    func setOption(_ id: String, _ value: String, reply: @escaping (AntigravityBridge, Int?) throws -> Void) throws {
        try request("session/set_config_option", ["sessionId": history.nativeID ?? "", "configId": id, "value": value]) { bridge, result, error in
            if error == nil, let options = result.given("configOptions") { bridge.configOptions = options }
            try reply(bridge, error)
        }
    }

    private func applyModel(then next: @escaping (AntigravityBridge) throws -> Void) throws {
        let option = AntigravityOption.find("model", in: configOptions)
        if option?.current == model { return try next(self) }
        // agy need not list its models when it resumes; it then decides itself.
        guard option == nil || option?.choices.contains(where: { $0.value == model }) == true else {
            throw AntigravityFailure("Antigravity doesn't offer this model. Choose another for this thread.")
        }
        try setOption("model", model) { bridge, error in
            guard error == nil else { throw AntigravityFailure(Self.failureMessage(error ?? -32603, "select this model")) }
            try next(bridge)
        }
    }

    /// A level agy doesn't offer for the model leaves its default.
    private func applyThinking(then next: @escaping (AntigravityBridge) throws -> Void) throws {
        let option = AntigravityOption.find("thought_level", in: configOptions)
        guard let thinking, let value = option?.value(forLevel: thinking), value != option?.current else { return try next(self) }
        try setOption("thought_level", value) { bridge, _ in try next(bridge) }
    }

    // MARK: - agy

    func receiveServer(_ frame: AntigravityFrame) throws {
        guard let method = frame["method"] as? String else {
            guard let id = frame["id"] as? Int, let reply = pending.removeValue(forKey: id) else { return }
            // A null result with no error is a plain acknowledgement.
            let code = frame.given("error").map { ($0 as? AntigravityFrame)?["code"] as? Int ?? -32603 }
            try reply(self, frame["result"] as? AntigravityFrame ?? [:], code)
            return
        }
        let params = frame["params"] as? AntigravityFrame ?? [:]
        if let id = frame["id"] {
            switch method {
            case "session/request_permission": try permission(id, params)
            case "elicitation/create": try elicitation(id, params)
            default: try server(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found"] as AntigravityFrame])
            }
            return
        }
        guard method == "session/update", let update = params["update"] as? AntigravityFrame else { return }
        if let session = params["sessionId"] as? String, let nativeID = history.nativeID, session != nativeID { return }
        try event(update)
    }

    // MARK: - The host

    func receiveHost(_ frame: AntigravityFrame) throws {
        if frame["type"] as? String == "register_tools" {
            relay.register(frame["tools"] as? [AntigravityFrame] ?? [])
            try respond(frame)
            if configuration.hostTools, !registered {
                registered = true
                try openWhenRegistered()
            }
            return
        }
        if frame["type"] as? String == "tool_response" {
            try relay.answer(frame)
            return try respond(frame)
        }
        // agy can ask while the conversation opens, and may not open it until it is answered.
        if frame["type"] as? String == "extension_ui_response" { return try answer(frame) }
        if let type = frame["type"] as? String, type == "input_gate_response" || type == "settle_gate_response" {
            try gates.take(answer: frame)?(frame)
            return
        }
        guard ready else {
            if ["abort", "abort_retry"].contains(frame["type"] as? String) { try cancelDialogs() }
            waiting.append(frame)
            return
        }
        switch frame["type"] as? String {
        case "prompt": try prompt(frame)
        case "set_input_gate", "set_settle_gate":
            _ = gates.enable(frame)
            try respond(frame)
        case "custom_message": try customMessage(frame)
        case "set_instructions":
            guard let text = frame["text"] as? String else { return try respond(frame, error: "Missing instructions.") }
            instructions[frame["section"] as? String ?? ""] = text
            try respond(frame)
        case "get_state":
            var data: AntigravityFrame = ["sessionId": history.session, "sessionFile": history.file.path,
                                          "model": ["provider": "google", "id": model], "isStreaming": running,
                                          // What moving the thread to another space asks before it stops the engine.
                                          "isCompacting": false, "pendingMessageCount": held.count]
            data["thinkingLevel"] = thinking
            try respond(frame, data)
        case "get_messages": try respond(frame, history.page(frame))
        case "get_session_stats": try respond(frame, stats)
        case "register_commands":
            commands = frame["commands"] as? [AntigravityFrame] ?? []
            try respond(frame)
        case "get_commands": try respond(frame, ["commands": commands + MuseSkills(configuration.skillRoots).commands])
        case "refresh_skills":
            composeInstructions()
            try respond(frame, ["changed": true])
        case "get_available_thinking_levels":
            try respond(frame, ["levels": AntigravityOption.find("thought_level", in: configOptions)?.levels ?? []])
        case "abort", "abort_retry": try abort(frame)
        case "clear_queue":
            let typed = held.filter { $0["type"] as? String == "prompt" }
            held.removeAll { $0["type"] as? String == "prompt" }
            let back = AdapterGates.reclaimed(typed)
            try respond(frame, ["steering": back.steering, "followUp": back.followUp])
            for message in typed { try respond(message) }
        case "set_session_name": try respond(frame)
        case "set_model": try setModel(frame)
        case "set_thinking_level":
            let option = AntigravityOption.find("thought_level", in: configOptions)
            guard let level = frame["level"] as? String, let value = option?.value(forLevel: level) else {
                return try respond(frame, error: "Antigravity doesn't offer this reasoning level for the model.")
            }
            try setOption("thought_level", value) { bridge, error in
                if error == nil { bridge.thinking = level }
                try bridge.respond(frame, error: error.map { Self.failureMessage($0, "change the reasoning level") })
            }
        case "new_session":
            guard !running, held.isEmpty, gatedInput == nil else { return try respond(frame, error: "Stop the current turn first.") }
            let destination = try AntigravityHistory(home: configuration.home, session: UUID().uuidString.lowercased(),
                                                     cwd: configuration.cwd, seed: nil)
            try open(destination, replacing: frame)
        case "compact": try respond(frame, error: "Antigravity compacts on its own.")
        default: try respond(frame, error: "Unsupported Antigravity command.")
        }
    }

    private func setModel(_ frame: AntigravityFrame) throws {
        let option = AntigravityOption.find("model", in: configOptions)
        guard frame["provider"] as? String == "google", let id = frame["modelId"] as? String,
              option == nil ? AntigravityHarness.validModel(id) : option?.choices.contains(where: { $0.value == id }) == true else {
            return try respond(frame, error: "Choose an Antigravity model.")
        }
        try setOption("model", id) { bridge, error in
            if let error { return try bridge.respond(frame, error: Self.failureMessage(error, "select this model")) }
            bridge.model = id
            bridge.stats.removeValue(forKey: "contextUsage")
            try bridge.host(["type": "session_stats_changed"])
            try bridge.applyThinking { try $0.respond(frame) }
        }
    }

    private func abort(_ frame: AntigravityFrame) throws {
        // A report held for a turn of its own must not restart what was stopped; its words go with the next prompt.
        held.removeAll { $0["type"] as? String == "custom_message" }
        try relay.cancelAll(answerPeer: true)
        guard running else { return try respond(frame) }
        // Stopped while the run waited to end: it ends as stopped, and a late answer to the first gate counts for nothing.
        if let waiting = settling {
            _ = gates.take(waiting.gate)
            settling = nil
            try respond(frame)
            return try askSettle(stop: "aborted", error: nil)
        }
        aborts.append(frame)
        guard stopDeadline == nil else { return }
        stopDeadline = now().advanced(by: stopTimeout)
        try server(["jsonrpc": "2.0", "method": "session/cancel", "params": ["sessionId": history.nativeID ?? ""]])
        try cancelDialogs()
    }

    private func customMessage(_ frame: AntigravityFrame) throws {
        guard let content = frame["content"] as? String else { return try respond(frame, error: "Missing report.") }
        var message: AntigravityFrame = ["role": "custom", "content": content, "display": frame["display"] as? Bool ?? false,
                                         "timestamp": timestamp()]
        message["customType"] = frame["customType"]
        message["details"] = frame["details"]
        try history.append(message)
        try host(["type": "message_end", "message": message])
        // A row for the thread alone is not the model's, now or with the next prompt.
        if frame["context"] as? Bool == false { return try respond(frame) }
        nextReport += 1
        reports.append((nextReport, Self.reportHeader + content))
        let delivery = frame["deliverAs"] as? String ?? "steer"
        guard delivery != "context", frame["triggerTurn"] as? Bool == true || (running && delivery == "steer") else {
            return try respond(frame)
        }
        var submission = frame
        submission["streamingBehavior"] = delivery
        try prompt(submission)
    }

    private func prompt(_ frame: AntigravityFrame) throws {
        // Refused before it can be held, where nothing would check it again.
        if frame["type"] as? String == "prompt" {
            let images = frame["images"] as? [AntigravityFrame] ?? []
            guard images.isEmpty || readsImages else { return try respond(frame, error: "This Antigravity can't read pictures.") }
            guard images.allSatisfy({ $0["mimeType"] is String && $0["data"] is String }) else {
                return try respond(frame, error: "Invalid image.")
            }
            guard !images.isEmpty || (frame["message"] as? String)?.isEmpty == false else {
                return try respond(frame, error: "Missing message.")
            }
            do { _ = try skills(in: frame["message"] as? String ?? "") }
            catch { return try respond(frame, error: (error as? AntigravityFailure)?.message) }
        }
        let steering = frame["streamingBehavior"] as? String == "steer"
        // A run waiting on a gate takes nothing; a running one takes a steer alone.
        if gatedInput != nil || settling != nil || running && (stopDeadline != nil || !steering) {
            held.append(frame)
            // A report's command is answered at once. The person's message is answered only once agy has it, so until
            // then the host keeps its own record and a Stop can take it back.
            if Self.answeredWhenHeld(frame) { try respond(frame) }
            return
        }
        try submit(frame, answered: false)
    }

    private static func answeredWhenHeld(_ frame: AntigravityFrame) -> Bool { frame["type"] as? String == "custom_message" }

    private func submitHeld() throws {
        let frame = held.removeFirst()
        try submit(frame, answered: Self.answeredWhenHeld(frame))
    }

    /// Holds the person's own message for the input gate before agy is sent it, a steer into a running turn too.
    private func submit(_ frame: AntigravityFrame, answered: Bool) throws {
        guard frame["type"] as? String == "prompt", gates.input, frame[Self.passed] == nil else {
            return try send(frame, answered: answered)
        }
        let steering = running
        let (id, request) = gates.ask("input_gate", ["text": frame["message"] as? String ?? "", "isStreaming": steering]) {
            [unowned self] answer in
            gatedInput = nil
            // The message still runs, as the person sent it, and the thread says its hooks added nothing.
            let rows = answer["timedOut"] as? Bool == true ? [gates.timeoutNote("before this message ran")]
                : answer["messages"] as? [AntigravityFrame] ?? []
            if answer["action"] as? String == "handled" {
                // A blocked steer leaves the run it was meant for as it is.
                if !steering { try host(["type": "agent_start"]) }
                try say(rows)
                if !steering { try host(["type": "agent_end"]) }
                if !answered { try respond(frame) }
                if running { try flushSteers() }
                while !running, gatedInput == nil, !held.isEmpty { try submitHeld() }
                if !running, gatedInput == nil, !steering || owesSettle { try settle() }
                return
            }
            try say(rows)
            keepForModel(rows)
            var passed = frame
            passed[Self.passed] = true
            // The run may have moved on while the hooks ran: a message then waits, as one arriving now would.
            if settling != nil || stopDeadline != nil { return held.insert(passed, at: 0) }
            try send(passed, answered: answered)
            // What arrived behind the gate: steers into the turn now running, the rest after it.
            try flushSteers()
        }
        gatedInput = id
        try host(request)
    }

    private func flushSteers() throws {
        // One at a time past the hooks, in the order they came.
        while gatedInput == nil, let index = held.firstIndex(where: { $0["streamingBehavior"] as? String == "steer" }) {
            let frame = held.remove(at: index)
            try submit(frame, answered: Self.answeredWhenHeld(frame))
        }
    }

    /// The host's rows, in the thread.
    private func say(_ rows: [AntigravityFrame]) throws {
        for row in rows {
            var message = row
            message["role"] = "custom"
            message["timestamp"] = timestamp()
            try finish(message)
        }
    }

    private static func contextText(_ rows: [AntigravityFrame]) -> [String] {
        rows.compactMap { $0["context"] as? Bool == false ? nil : $0["content"] as? String }
    }

    /// Rows the model reads with whatever it is sent next.
    private func keepForModel(_ rows: [AntigravityFrame]) {
        for text in Self.contextText(rows) {
            nextReport += 1
            reports.append((nextReport, Self.reportHeader + text))
        }
    }

    /// Writes one prompt. A held report was `answered` when it was taken.
    private func send(_ frame: AntigravityFrame, answered: Bool) throws {
        let custom = frame["type"] as? String == "custom_message"
        let continuation = frame[Self.carried] != nil
        let carried = inFlight.reduce(into: Set<Int>()) { $0.formUnion($1.reports) }
        let dueReports = reports.filter { !carried.contains($0.id) }
        // Another prompt already took the report this one was to deliver.
        if custom, !continuation, dueReports.isEmpty {
            if !answered { try respond(frame) }
            return
        }
        let handoff = inFlight.contains(where: \.handoff) ? nil : history.handoff
        // agy never says when it compacts, so a running goal goes with every turn.
        let due = instructions.filter { section, text in
            let repeats = section == KestrelFeatures.goalSection && text != KestrelFeatures.goalWithdrawn && (!running || continuation)
            return !text.isEmpty && (sentInstructions[section] != text || repeats)
                && !inFlight.contains { $0.sections[section] == text }
        }
        let message = custom && !continuation ? "" : frame["message"] as? String ?? ""
        var texts = [String]()
        if let handoff { texts.append(handoff) }
        texts += due.sorted { $0.key < $1.key }.map { "[Shepherd instructions for this thread]\n" + $0.value }
        texts += dueReports.map { $0.text }
        // A skill removed while its message waited goes as the words typed.
        let named = (try? skills(in: message)) ?? (picked: [], words: message)
        texts += named.picked.map { "[Shepherd]\nThe person picked the skill \($0.name). Read \($0.url.path) and follow it." }
        // Without its skill tokens: agy may read a leading slash as a command of its own.
        if !named.words.isEmpty { texts.append(named.words) }
        var blocks: [AntigravityFrame] = texts.map { ["type": "text", "text": $0] }
        let images = custom ? [] : frame["images"] as? [AntigravityFrame] ?? []
        for image in images {
            blocks.append(["type": "image", "mimeType": image["mimeType"] as? String ?? "", "data": image["data"] as? String ?? ""])
        }

        try flush()
        nextPrompt += 1
        let prompt = nextPrompt
        inFlight.append(Sent(id: prompt, reports: Set(dueReports.map { $0.id }), sections: due, handoff: handoff != nil))
        try request("session/prompt", ["sessionId": history.nativeID ?? "", "prompt": blocks]) { bridge, result, error in
            try bridge.finished(prompt, result: result, error: error)
        }
        if !running {
            running = true
            owesSettle = false
            lastReason = "end_turn"
            turnError = nil
            try host(["type": "agent_start"])
            try host(["type": "turn_start"])
        }
        if !custom {
            let shown: AntigravityFrame = ["role": "user", "content": [["type": "text", "text": message]] + images,
                                           "timestamp": timestamp()]
            try history.append(shown)
            try host(["type": "message_start", "message": shown])
            try host(["type": "message_end", "message": shown])
        }
        if !answered { try respond(frame) }
    }

    /// agy answered a prompt. The turn ends when it has answered them all.
    private func finished(_ prompt: Int, result: AntigravityFrame, error: Int?) throws {
        guard let index = inFlight.firstIndex(where: { $0.id == prompt }) else { return }
        if let error {
            turnError = Self.failureMessage(error, "finish the turn")
        } else {
            try delivered(index)
            lastReason = result["stopReason"] as? String ?? "end_turn"
        }
        inFlight.remove(at: index)
        if inFlight.isEmpty { try finishTurn() }
    }

    /// agy took what went with a prompt: it isn't sent again.
    func delivered(_ index: Int) throws {
        guard inFlight.indices.contains(index) else { return }
        let entry = inFlight[index]
        reports.removeAll { entry.reports.contains($0.id) }
        sentInstructions.merge(entry.sections) { _, new in new }
        if entry.handoff { try history.handoffDelivered() }
        inFlight[index] = Sent(id: entry.id, reports: [], sections: [:], handoff: false)
    }

    private func finishTurn(failing: String? = nil) throws {
        guard running else { return }
        // Given up while the run waited to end: it ends now.
        if let waiting = settling {
            _ = gates.take(waiting.gate)
            settling = nil
            return try endRun(stop: failing == nil ? waiting.stop : "error", error: failing ?? waiting.error, failing: failing)
        }
        try flush()
        try closeTools()
        try cancelDialogs()
        var error = failing ?? turnError
        var stop = "stop"
        switch lastReason {
        case "max_tokens": stop = "length"
        case "cancelled": stop = "aborted"
        case "max_turn_requests": error = error ?? "Antigravity reached its limit of model requests for one turn. Send a message to continue."
        case "refusal": error = error ?? "Antigravity's model declined to continue."
        default: break
        }
        if error != nil { stop = "error" }
        inFlight.removeAll()
        // agy can end the turn before it reads the cancel.
        let stopAsked = stopDeadline != nil || !aborts.isEmpty
        stopDeadline = nil
        turnError = nil
        tools.removeAll()
        guard gates.settle, failing == nil else { return try endRun(stop: stop, error: error, failing: failing) }
        // The run stays open until the gate answers; a Stop it was waiting on is done.
        let stopped = aborts
        aborts.removeAll()
        for frame in stopped { try respond(frame) }
        try askSettle(stop: stop, error: error, stopped: stopAsked)
    }

    /// Asks whether the run may end; a completed one a hook or the goal sends back goes on in another turn.
    private func askSettle(stop: String, error: String?, stopped: Bool = false) throws {
        let outcome = stop == "aborted" || stop == "error" ? stop : stopped ? "aborted" : "completed"
        let (id, request) = gates.ask("settle_gate", ["outcome": outcome]) { [unowned self] answer in
            settling = nil
            let timedOut = answer["timedOut"] as? Bool == true
            let rows = timedOut ? [gates.timeoutNote("before the turn ended")] : answer["messages"] as? [AntigravityFrame] ?? []
            try say(rows)
            let back = Self.contextText(rows.filter { !AdapterGates.isHelperReport($0) }).joined(separator: "\n")
            if outcome == "completed", answer["continue"] as? Bool == true, !back.isEmpty {
                lastReason = "end_turn"
                keepForModel(rows.filter(AdapterGates.isHelperReport))
                try send(["type": "custom_message", "message": back, Self.carried: true], answered: true)
                return try flushSteers()
            }
            keepForModel(rows)
            try endRun(stop: stop, error: error, failing: nil)
        }
        settling = (id, stop, error)
        try host(request)
    }

    /// The host's end of the run, which can span several of agy's turns.
    private func endRun(stop: String, error: String?, failing: String?) throws {
        var ending: AntigravityFrame = ["type": "agent_end"]
        if stop != "stop" {
            var message = assistant([], stop: stop)
            message["errorMessage"] = error
            try finish(message)
            ending["messages"] = [message]
        }
        running = false
        try host(["type": "turn_end"])
        try host(ending)
        let stopped = aborts
        aborts.removeAll()
        // Settling tells the host that every message it handed over is spent, so it waits for the held ones. Nothing held
        // goes to a process being given up: unsettled, the host keeps the person's message and queues it again on Retry.
        let settles: Bool
        if failing == nil {
            settles = held.isEmpty
        } else {
            settles = !held.contains { $0["type"] as? String == "prompt" }
        }
        if settles { try settle() } else if failing == nil { owesSettle = true }
        for frame in stopped { try respond(frame) }
        guard failing == nil, !settles else { return }
        while !running, gatedInput == nil, !held.isEmpty { try submitHeld() }
        // A held report another prompt had already carried starts no turn.
        if !running, gatedInput == nil { try settle() }
    }

    private func settle() throws {
        owesSettle = false
        try host(["type": "agent_settled"])
    }

    // MARK: - Time and endings

    var deadline: ContinuousClock.Instant? { [stopDeadline, chunkDeadline].compactMap { $0 }.min() }

    func tick() throws {
        for resume in gates.takeExpired(now: Date()) { try resume(["timedOut": true]) }
        if let chunkDeadline, now() >= chunkDeadline { try flush() }
        if let stopDeadline, now() >= stopDeadline { throw try fail("Antigravity didn't stop. Retry to reopen the thread.") }
    }

    /// The process is no use any more: a turn under way ends failed, once.
    func fail(_ message: String) throws -> AntigravityFailure {
        lastReason = "end_turn"
        try finishTurn(failing: message)
        return AntigravityFailure(message)
    }

    func disconnected() throws -> AntigravityFailure { try fail("Antigravity disconnected. Retry to resume the thread.") }

    // MARK: - Messages

    func timestamp() -> Double { Date().timeIntervalSince1970 * 1000 }

    func assistant(_ blocks: [AntigravityFrame], stop: String = "stop") -> AntigravityFrame {
        ["role": "assistant", "content": blocks, "provider": "google", "model": model, "api": "antigravity:acp",
         "stopReason": stop, "timestamp": timestamp()]
    }

    /// A row of Shepherd's own in the thread.
    func notice(_ text: String) throws {
        try finish(["role": "custom", "customType": "shepherd.antigravity", "display": true, "content": text, "timestamp": timestamp()])
    }

    func finish(_ message: AntigravityFrame) throws {
        try history.append(message)
        try host(["type": "message_end", "message": message])
    }
}
