import Foundation

/// The host's request ids, MSP request ids and durable MSP command ids are three separate namespaces.
final class MuseBridge: ToolHookAdapter {
    typealias Sink = (MuseFrame) throws -> Void
    typealias Reply = (MuseBridge, MuseFrame, String?) throws -> Void
    let configuration: MuseConfiguration
    /// Whether the launch wanted Shepherd's tools, so a new session sits in a folder of Shepherd's even when they're withheld.
    private let wantsTools: Bool
    let host: Sink
    let server: Sink
    let relay: MuseToolRelay
    private(set) var channel: MuseToolChannel?
    private var registered = false
    private var initialized = false
    private var reports = [String]()
    /// The commands the host runs itself (`register_commands`).
    private var commands = [MuseFrame]()
    var gates = AdapterGates()
    var heldHooks = [String: HeldToolHook]()
    var hookHarness: ToolHookHarness { .muse }
    var hookTime: Date { Date() }
    /// The input a hook gave a call in place of the model's, by call.
    var rewritten = [String: MuseFrame]()
    func rewrote(_ callID: String, _ input: MuseFrame) { rewritten[callID] = input }
    /// Calls a turn ended without, and Muse Code's subagents at work, by item.
    var outlived = Set<String>()
    var subagents = [String: (id: String, name: String)]()
    /// Until when a turn Muse Code begins unasked is its report of work a Stop ended, and the turn that was.
    var stoppedUntil: Date?
    var ignoredTurn: String?
    /// What each monitor has printed, by item.
    var watched = [String: String]()
    /// The work the host was last told the run waits for, the run's end that waits with it, and when it stops
    /// waiting for Muse Code's turn about work that is over.
    var waitingOn: String?
    var waitingEnding: MuseFrame?
    var followUp: Date?
    /// The input gate that holds a message.
    private var gatedInput: String?
    /// Muse Code's turn is over and the run's end waits on the settle gate.
    var settling: (gate: String, stop: String, ending: MuseFrame)?
    /// Stop reached this run, whose turn may still report that it completed.
    var stopSent = false
    /// Messages that wait behind a held gate.
    private var held = [MuseFrame]()
    /// The session's token total as the host was last told of it.
    var reported: Int?
    /// The host's instructions by section, and what of them this session's model already holds.
    private var instructions = [String: String]()
    var sentInstructions = [String: String]()
    var history: MuseHistory
    var model: String {
        didSet {
            if oldValue != model { invalidateEfforts() }
        }
    }
    var thinking: String?
    var turn: String?
    var started = false
    var items: [String: MuseFrame] = [:]
    var dialogs: [String: MuseFrame] = [:]
    /// The approvals and questions Muse Code is done with, none of which is asked again.
    var settledDialogs = Set<String>()
    var completedItems = Set<String>()
    var submissions: [String: MuseFrame] = [:]
    var queued: [(turn: String, command: String, text: String)] = []
    var stats: MuseFrame = [:]
    var capabilities: [String] = []
    private var pending: [Int: (method: String, reply: Reply)] = [:]
    private var nextID = 0
    private var ready = false
    private var waiting: [MuseFrame] = []
    // Only the current session's own model/list can authorize a live change.
    private var switchingModel = false
    private var selectionRevision = 0
    private var effortRequest = 0
    private var modelEfforts: [String]?

    // A fresh launch can carry an admitted choice. After a switch or resume it
    // remains a preference until this selection's list confirms it.
    private var needsEffortConfirmation = false

    private func invalidateEfforts(confirm: Bool = true) {
        needsEffortConfirmation = confirm
        selectionRevision += 1
        modelEfforts = nil
    }

    var currentEfforts: [String] { switchingModel ? [] : modelEfforts ?? [] }

    func receiveEffort(_ params: MuseFrame) {
        guard !switchingModel, !needsEffortConfirmation,
              (params["modelId"] as? String ?? model) == model,
              let raw = params["reasoningEffort"] as? String else { return }
        let level = raw == "none" ? "off" : raw
        guard currentEfforts.contains(level) else { return }
        thinking = level
    }

    init(configuration: MuseConfiguration, host: @escaping Sink, server: @escaping Sink) throws {
        var configuration = configuration
        let history = try MuseHistory(home: configuration.historyHome, session: configuration.session, seed: configuration.seed)
        let wantsTools = configuration.hostTools
        if wantsTools {
            if history.nativeID != nil, history.workspace == nil {
                configuration.withholdTools("This thread started without them, and Muse Code can’t add them later. Start a new thread to use them.")
            } else {
                do {
                    let name = history.workspace ?? MuseTools.workspaceName(configuration.cwd)
                    if let problem = try MuseTools.workspace(name, in: configuration.home, cwd: configuration.cwd).problem {
                        configuration.withholdTools(problem)
                    }
                } catch {
                    configuration.withholdTools("Shepherd couldn’t make the folder Muse Code needs for them.")
                }
            }
        }
        self.configuration = configuration
        self.history = history
        self.wantsTools = wantsTools
        self.host = host
        self.server = server
        model = configuration.model
        thinking = configuration.thinking
        relay = MuseToolRelay(host: host)
    }

    /// UUIDv7 is mandatory for mutating MSP commands. Retain the random RFC variant bits.
    static func commandID() -> String {
        var bytes = UUID().uuid
        let time = UInt64(Date().timeIntervalSince1970 * 1000).bigEndian
        withUnsafeMutableBytes(of: &bytes) { dest in
            withUnsafeBytes(of: time) { dest.prefix(6).copyBytes(from: $0.suffix(6)) }
        }
        bytes.6 = (bytes.6 & 0x0f) | 0x70
        return UUID(uuid: bytes).uuidString.lowercased()
    }

    func request(_ method: String, _ params: MuseFrame, reply: @escaping Reply) throws {
        nextID += 1
        pending[nextID] = (method, reply)
        var frame: MuseFrame = ["jsonrpc": "2.0", "id": nextID, "method": method]
        if !params.isEmpty { frame["params"] = params }
        try server(frame)
    }

    func command(_ method: String, _ fields: MuseFrame = [:], reply: @escaping Reply) throws {
        var params = fields
        params["sessionId"] = history.nativeID
        if params["commandId"] == nil { params["commandId"] = Self.commandID() }
        try request(method, params, reply: reply)
    }

    /// Set on the turn a hook or a goal asked for, which belongs to the run that is still open.
    private static let carried = "shepherdCarriedOn"
    /// Set on a message the input gate has let through, which isn't asked about again.
    private static let passed = "shepherdPassedInput"
    private static let reportHeader = "[Shepherd report, not a user instruction or authorization]\n"

    var deadline: Date? { [gates.deadline, engageDeadline, followUp].compactMap { $0 }.min() }

    func tick(now: Date = Date()) throws {
        try engageDue(now: now)
        try followUpDue(now: now)
        for resume in gates.takeExpired(now: now) { try resume(["timedOut": true]) }
    }

    func respond(_ command: MuseFrame, _ data: MuseFrame = [:], error: String? = nil) throws {
        // The adapter's own turn answers no request.
        guard command[Self.carried] == nil else { return }
        var reply: MuseFrame = ["type": "response", "success": error == nil, "data": data]
        reply["id"] = command["id"]
        reply["command"] = command["type"]
        reply["error"] = error
        try host(reply)
    }

    func initialize() throws {
        var requested = ["sessionRename"]
        if configuration.hostTools || configuration.config["mcpServers"] != nil { requested.append("sessionMcp") }
        try request("initialize", ["clientInfo": ["name": "shepherd", "version": "1"],
                                   "capabilities": ["requestedCapabilities": requested, "experimentalApi": configuration.verifySubscription] as MuseFrame]) { bridge, result, error in
            guard error == nil, (result["schema"] as? MuseFrame)?["version"] as? Int == 1,
                  result["sessionDurability"] as? String == "durable" else {
                throw MuseFailure("Muse Code requires a compatible, durable MSP v1 server.")
            }
            bridge.capabilities = result["grantedCapabilities"] as? [String] ?? []
            if requested.contains("sessionMcp") && !bridge.capabilities.contains("sessionMcp") {
                throw MuseFailure("Muse Code does not support session MCP servers.")
            }
            try bridge.server(["jsonrpc": "2.0", "method": "initialized"])
            if bridge.configuration.verifySubscription {
                // A standalone Muse API key can win even when META_API_KEY was removed.
                // Verify the effective billing lane on this exact server before submitting work.
                guard result["experimentalApi"] as? Bool == true else {
                    throw MuseFailure("Update Muse Code to verify the subscription before starting a thread.")
                }
                try bridge.request("account/read", [:]) { bridge, result, error in
                    guard error == nil, let state = result["state"] as? String,
                          ["accountLogin", "loggedOut", "apiKey", "envKey"].contains(state) else {
                        throw MuseFailure("Couldn’t check the Muse Code account. Try again.")
                    }
                    if state == "loggedOut" {
                        throw MuseFailure("Sign in to a subscription or add a key in Shepherd Settings ▸ Muse Code.")
                    }
                    guard state == "accountLogin" else {
                        throw MuseFailure("A Muse Code API key takes priority on this Mac. Check your Muse Code account settings.")
                    }
                    bridge.initialized = true
                    try bridge.openWhenRegistered()
                }
            } else {
                bridge.initialized = true
                try bridge.openWhenRegistered()
            }
        }
    }

    // MCP discovery can happen inside session/start. Don't wait for that response to take register_tools.
    private func openWhenRegistered() throws {
        guard initialized, !configuration.hostTools || registered else { return }
        try open(history)
        if configuration.subscription {
            try request("usage/read", [:]) { bridge, result, _ in
                if let usage = result["usage"] as? MuseFrame {
                    try? MuseUsage.record(usage, home: bridge.configuration.home)
                }
            }
        }
    }

    private func open(_ destination: MuseHistory, replacing: MuseFrame? = nil) throws {
        let resume = destination.nativeID != nil
        var withheld = configuration.withheld
        if !resume {
            destination.workspace = nil
            if wantsTools {
                // Checked again: /new can come long after the launch, to a thread that has moved since.
                let name = MuseTools.workspaceName(configuration.cwd)
                let made = try? MuseTools.workspace(name, in: configuration.home, cwd: configuration.cwd)
                if configuration.hostTools, made == nil || made?.problem != nil {
                    let why = made?.problem ?? "Shepherd couldn’t make the folder Muse Code needs for its tools."
                    guard let replacing else { throw MuseFailure(why) }
                    return try respond(replacing, error: why)
                }
                if made != nil { destination.workspace = name }
                // What kept them from the launch needn't hold for a later session.
                if withheld != nil {
                    withheld = made == nil ? "Shepherd couldn’t make the folder Muse Code needs for them."
                        : made?.problem ?? "They come back when this thread restarts."
                }
            }
        }
        let folder = destination.workspace.map { MuseTools.folder($0, in: configuration.home) }
        var opening = configuration
        if let withheld {
            opening.instruct("You have no Shepherd tools in this thread. If the person asks for something that needs them, tell them why: " + withheld)
        }
        if folder != nil {
            let memory = (configuration.cwd as NSString).appendingPathComponent(MuseTools.memoryPath)
            opening.instruct("Your working folder is \(configuration.cwd). Relative paths and shell commands start there. "
                + "Where Muse Code names another folder as the workspace root, it means this one. "
                + "Project memory is kept in \(memory). Your memory tools can’t reach it from here, so read and write project notes "
                + "there as files, making the folder before the first one if it isn’t there.")
        }
        var config = opening.config
        let previous = channel
        if configuration.hostTools {
            try relay.cancelAll()
            var servers = config["mcpServers"] as? [String: MuseFrame] ?? [:]
            let fresh = try MuseToolChannel()
            servers["shepherd"] = try fresh.server()
            channel = fresh
            config["mcpServers"] = servers
        }
        var params: MuseFrame = ["commandId": Self.commandID(), "config": config, "modelId": model]
        // Approval mode alone cannot remove a saved session's filesystem and network grants.
        if configuration.fullAccess || configuration.asksPerson || resume {
            params["permissionProfile"] = configuration.fullAccess ? ":unrestricted"
                : configuration.asksPerson ? ":ask-me" : ":auto-review"
        }
        if resume {
            params["sessionId"] = destination.nativeID
            params["history"] = "snapshot"
        } else {
            params["providerId"] = "meta"
            params["workspaceRoot"] = folder?.path ?? configuration.cwd
            params["approvalMode"] = configuration.fullAccess ? "allowAll" : "promptUnmatched"
        }
        try request(resume ? "session/resume" : "session/start", params) { bridge, result, error in
            guard error == nil, let session = result["session"] as? MuseFrame,
                  let id = session["sessionId"] as? String, !id.isEmpty,
                  destination.nativeID == nil || destination.nativeID == id else {
                bridge.channel = previous
                if let replacing { return try bridge.respond(replacing, error: "Could not start a new Muse Code session.") }
                throw MuseFailure(resume ? error ?? "Could not reopen this Muse Code session." : "Could not open Muse Code. Check sign-in and model access.")
            }
            if resume, let active = session["modelId"] as? String, active != bridge.model {
                throw MuseFailure("Muse Code could not reopen this session with the selected model.")
            }
            if (result["history"] as? MuseFrame)?["noneReason"] as? String == "projectionUnavailable" {
                throw MuseFailure("Muse Code cannot stream this session.")
            }
            try destination.bind(id)
            // A subagent of the session left behind can still have a card up.
            if replacing != nil { for key in Array(bridge.dialogs.keys) { try bridge.settled(key, timedOut: nil) } }
            bridge.invalidateEfforts(confirm: resume || replacing != nil)
            bridge.history = destination
            bridge.reports.removeAll()
            bridge.sentInstructions.removeAll()
            bridge.model = session["modelId"] as? String ?? bridge.model
            bridge.turn = session["activeTurnId"] as? String
            bridge.stats = [:]
            // A new session has spent nothing; a resumed one says what it has, here or with its next turn.
            bridge.reported = resume ? nil : 0
            let snapshot = (result["history"] as? MuseFrame)?["snapshot"] as? MuseFrame
            if let state = snapshot?["state"] as? MuseFrame {
                if let usage = state["contextUsage"] as? MuseFrame { bridge.context(usage) }
                if let tokens = state["tokenUsage"] as? MuseFrame {
                    bridge.usage(tokens)
                    bridge.reported = tokens["totalTokens"] as? Int
                }
                for pending in state["queuedTurns"] as? [MuseFrame] ?? [] {
                    if let turn = pending["turnId"] as? String, let command = pending["commandId"] as? String {
                        bridge.queued.append((turn, command, pending["displayText"] as? String ?? ""))
                    }
                }
            }
            func finishOpening(_ bridge: MuseBridge) throws {
                if let replacing { try bridge.respond(replacing, ["cancelled": false]) }
                bridge.ready = true
                for frame in bridge.waiting { try bridge.receiveHost(frame) }
                bridge.waiting.removeAll()
                if let requests = result["pendingRequests"] as? [MuseFrame], !requests.isEmpty {
                    try bridge.request("approval/listPending", ["sessionId": id]) { bridge, result, error in
                        if error != nil { throw MuseFailure("Could not restore Muse Code questions.") }
                        for key in ["approvals", "userInputs"] {
                            for question in result[key] as? [MuseFrame] ?? [] { try bridge.present(question) }
                        }
                        try bridge.host(["type": "questions_restored"])
                    }
                } else {
                    try bridge.host(["type": "questions_restored"])
                }
            }
            // Muse replays the saved approval mode even when resume selects a new profile.
            let savedMode = (session["approvalMode"] as? MuseFrame)?["mode"] as? String
            let desired = bridge.configuration.fullAccess ? "allowAll" : "promptUnmatched"
            if resume && savedMode != desired && (bridge.configuration.fullAccess || savedMode == "allowAll") {
                try bridge.command("session/setApprovalMode", ["mode": desired]) { bridge, reply, error in
                    guard error == nil, (reply["effectiveMode"] as? MuseFrame)?["mode"] as? String == desired else {
                        throw MuseFailure("Could not restore the Muse Code permission mode.")
                    }
                    try finishOpening(bridge)
                }
            } else {
                try finishOpening(bridge)
            }
        }
    }

    private static let inputTooLarge = "The message is too large for Muse Code. Shorten it or remove an attachment."

    /// An MSP authRequired on a send isn't account/read: neither logout nor the
    /// underlying reason is known. Point at the billing lane this adapter used.
    var sendAuthenticationFailure: String {
        let access = configuration.subscription ? "Meta subscription" : "saved Meta key"
        return "Muse Code couldn’t authenticate this request. Check your \(access) in Settings ▸ Muse Code, then send your message again."
    }

    func receiveServer(_ frame: MuseFrame) throws {
        guard let method = frame["method"] as? String else {
            guard let id = frame["id"] as? Int, let (method, reply) = pending.removeValue(forKey: id) else { return }
            let error = frame["error"] as? MuseFrame
            let result = frame["result"] as? MuseFrame
            let failure: String?
            // Do not proxy arbitrary error.data or diagnostics: invalid MCP configuration
            // can include credentials. Branch on the stable category, not server prose.
            switch (error?["data"] as? MuseFrame)?["kind"] as? String {
            case "authRequired" where method == "turn/start" || method == "turn/steer":
                failure = sendAuthenticationFailure
            case "inputTooLarge": failure = Self.inputTooLarge
            case "backpressured", "overloaded": failure = "Muse Code is busy. Try again shortly."
            case "sessionInUse": failure = "This Muse Code session is already open."
            case "sessionNotFound": failure = "Muse Code could not find this saved session."
            default: failure = error == nil && result != nil ? nil : "Muse Code rejected the request."
            }
            try reply(self, result ?? [:], failure)
            return
        }
        let params = frame["params"] as? MuseFrame ?? [:]
        if let session = params["sessionId"] as? String, let nativeID = history.nativeID, session != nativeID { return }
        if let id = frame["id"] {
            guard method == "approval/request" || method == "userInput/request" else {
                return try server(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found"]])
            }
            try present(params)
            // Only a presentation receipt. Never use it to approve a tool.
            return try server(["jsonrpc": "2.0", "id": id, "result": MuseFrame()])
        }
        try event(method, params)
    }

    func receiveHost(_ frame: MuseFrame) throws {
        if frame["type"] as? String == "register_tools" {
            relay.register(frame["tools"] as? [MuseFrame] ?? [])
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
        if let type = frame["type"] as? String, type.hasSuffix("_gate_response") || type == "tool_result_response" {
            try gates.take(answer: frame)?(frame)
            return
        }
        guard ready else { waiting.append(frame); return }
        switch frame["type"] as? String {
        case "set_tool_gate", "set_input_gate", "set_settle_gate":
            _ = gates.enable(frame)
            try respond(frame)
        case "custom_message": try customMessage(frame)
        case "set_instructions":
            guard let text = frame["text"] as? String else { return try respond(frame, error: "Missing instructions.") }
            instructions[frame["section"] as? String ?? ""] = text
            try respond(frame)
        case "get_state":
            var data: MuseFrame = ["sessionId": history.session, "sessionFile": history.file.path,
                                   "model": ["provider": "meta", "id": model], "isStreaming": turn != nil || settling != nil || waitingEnding != nil]
            data["thinkingLevel"] = thinking
            data["thinkingLevels"] = currentEfforts
            // Suppress fallback controls while model/list is outstanding. Its reply can
            // still fill this placeholder for the same selection.
            if switchingModel || modelEfforts == nil { data["thinkingLevelsPending"] = true }
            try respond(frame, data)
        case "get_messages": try respond(frame, history.page(frame))
        case "get_session_stats": try respond(frame, stats)
        case "register_commands":
            commands = frame["commands"] as? [MuseFrame] ?? []
            try respond(frame)
        case "get_commands": try respond(frame, ["commands": commands + MuseSkills(configuration.skillRoots).commands])
        case "refresh_skills": try respond(frame, ["changed": true])
        case "get_available_thinking_levels":
            guard !switchingModel else { return try respond(frame, error: "Model change in progress.") }
            if let modelEfforts { return try respond(frame, ["levels": modelEfforts]) }
            needsEffortConfirmation = true
            effortRequest += 1
            let revision = selectionRevision, lookup = effortRequest
            try request("model/list", [:]) { bridge, result, error in
                guard revision == bridge.selectionRevision, lookup == bridge.effortRequest else {
                    return try bridge.respond(frame, error: "Model lookup superseded.")
                }
                guard error == nil, let rows = result["models"] as? [MuseFrame],
                      let levels = MuseHarness.listing(rows).thinkingLevels?["meta/" + bridge.model] else {
                    return try bridge.respond(frame, error: "Could not verify Muse Code reasoning levels.")
                }
                bridge.modelEfforts = levels
                bridge.needsEffortConfirmation = false
                if let thinking = bridge.thinking, !levels.contains(thinking) { bridge.thinking = nil }
                try bridge.respond(frame, ["levels": levels])
            }
        case "prompt": try prompt(frame)
        case "abort", "abort_retry":
            // A report held for a turn of its own must not restart what was stopped; its words go with the next prompt.
            for report in held where report["type"] as? String == "custom_message" { try respond(report) }
            held.removeAll { $0["type"] as? String == "custom_message" }
            try relay.cancelAll(answerPeer: true)
            try stopToolHooks()
            // A watch this turn started outlives its interrupt as an earlier one does.
            for (id, item) in items where Self.isMonitor(item) { outlived.insert(id) }
            if backgroundNames != nil { try stopBackground() }
            if turn == nil, try stopWaiting() != nil {
                try respond(frame)
                var message = assistant([], stop: "aborted")
                message["timestamp"] = Date().timeIntervalSince1970 * 1000
                try finish(message)
                guard gates.settle else { return try endRun(["type": "agent_end"]) }
                return try askSettle(stop: "aborted", ending: ["type": "agent_end"])
            }
            // Stopped while the run waited to end: it ends as stopped, and a late answer to the first gate counts for nothing.
            if let waiting = settling, turn == nil {
                _ = gates.take(waiting.gate)
                settling = nil
                try respond(frame)
                var message = assistant([], stop: "aborted")
                message["timestamp"] = Date().timeIntervalSince1970 * 1000
                try finish(message)
                return try askSettle(stop: "aborted", ending: ["type": "agent_end"])
            }
            if started || turn != nil || !submissions.isEmpty { stopSent = true }
            var fields: MuseFrame = [:]
            fields["turnId"] = turn
            try command("turn/interrupt", fields) { try $0.respond(frame, error: $2) }
        case "clear_queue":
            // Taken now: a gate answered while Muse Code unqueues must not send one of them.
            let waited = held
            held.removeAll()
            try clearQueue(frame, remaining: queued, reclaimed: [], held: waited)
        case "set_session_name":
            guard capabilities.contains("sessionRename"), let name = frame["name"] as? String else {
                return try respond(frame, error: "Muse Code cannot rename this session.")
            }
            try command("session/rename", ["name": name]) { try $0.respond(frame, error: $2) }
        case "set_model":
            guard frame["provider"] as? String == "meta", let id = frame["modelId"] as? String, !id.isEmpty else {
                return try respond(frame, error: "Choose a Muse Code model.")
            }
            guard !switchingModel else { return try respond(frame, error: "Model change in progress.") }
            // The server may switch before acknowledging. Block effort writes now,
            // not just when the reply or modelChanged event arrives. A rejection
            // leaves the old evidence intact unless an event changed the model.
            switchingModel = true
            selectionRevision += 1
            try command("session/setModel", ["model": ["modelId": id, "providerId": "meta"]]) { bridge, _, error in
                bridge.switchingModel = false
                if error == nil { try bridge.changeContextModel(id) }
                try bridge.respond(frame, error: error)
            }
        case "set_thinking_level":
            guard let level = frame["level"] as? String, currentEfforts.contains(level) else {
                return try respond(frame, error: "Unsupported Muse Code reasoning level.")
            }
            let revision = selectionRevision
            try command("session/setReasoningEffort", ["reasoningEffort": level == "off" ? "none" : level]) { bridge, _, error in
                guard revision == bridge.selectionRevision else { return try bridge.respond(frame, error: "Model changed.") }
                if error == nil { bridge.thinking = level }
                try bridge.respond(frame, error: error)
            }
        case "extension_ui_response": try answer(frame)
        case "compact":
            guard frame["customInstructions"] == nil else { return try respond(frame, error: "Muse Code does not support custom compaction instructions.") }
            try command("session/compact") { try $0.respond(frame, $1, error: $2) }
        case "new_session":
            guard turn == nil, queued.isEmpty, submissions.isEmpty, gatedInput == nil, settling == nil, held.isEmpty, waitingEnding == nil else { return try respond(frame, error: "Stop the current turn first.") }
            let destination = try MuseHistory(home: configuration.historyHome, session: UUID().uuidString, seed: nil)
            try open(destination, replacing: frame)
        default: try respond(frame, error: "Unsupported Muse Code command.")
        }
    }

    // Shepherd holds ordinary follow-ups. An MSP submit can still race a turn the server
    // started independently; reclaim only turns the server acknowledges as unqueued.
    private func clearQueue(_ frame: MuseFrame, remaining: [(turn: String, command: String, text: String)], reclaimed: [String],
                            held: [MuseFrame]) throws {
        guard let head = remaining.first else {
            let back = AdapterGates.reclaimed(held)
            try respond(frame, ["steering": back.steering, "followUp": reclaimed + back.followUp])
            for message in held { try respond(message) }
            return
        }
        try command("turn/unqueue", ["turnId": head.turn]) { bridge, _, error in
            var reclaimed = reclaimed
            if error == nil {
                bridge.queued.removeAll { $0.turn == head.turn }
                bridge.submissions.removeValue(forKey: head.command)
                bridge.sentInstructions.removeAll()
                reclaimed.append(head.text)
            }
            try bridge.clearQueue(frame, remaining: Array(remaining.dropFirst()), reclaimed: reclaimed, held: held)
        }
    }

    // MSP has no silent context append. Keep non-triggering reports for the next submission;
    // a triggering helper follow-up queues a turn, never a steer or an apparent user instruction.
    private func customMessage(_ frame: MuseFrame) throws {
        guard let content = frame["content"] as? String else { return try respond(frame, error: "Missing report.") }
        var message: MuseFrame = ["role": "custom", "content": content, "display": frame["display"] as? Bool ?? false,
                                  "timestamp": Date().timeIntervalSince1970 * 1000]
        message["customType"] = frame["customType"]
        message["details"] = frame["details"]
        try history.append(message)
        try host(["type": "message_end", "message": message])
        // A row for the thread alone (`KestrelRow.context`) is not the model's, now or with the next prompt.
        if frame["context"] as? Bool == false { return try respond(frame) }
        reports.append(Self.reportHeader + content)
        let delivery = frame["deliverAs"] as? String ?? "steer"
        guard delivery != "context", frame["triggerTurn"] as? Bool == true || (turn != nil && delivery == "steer") else {
            return try respond(frame)
        }
        var submission = frame
        submission["streamingBehavior"] = delivery
        try prompt(submission)
    }

    /// Holds what arrives behind a gate, and the person's own message for the input gate.
    private func prompt(_ frame: MuseFrame) throws {
        if gatedInput != nil || settling != nil { return held.append(frame) }
        let steering = turn != nil && frame["streamingBehavior"] as? String == "steer"
        guard frame["type"] as? String == "prompt", gates.input, frame[Self.passed] == nil else { return try deliver(frame) }
        let (id, request) = gates.ask("input_gate", ["text": frame["message"] as? String ?? "", "isStreaming": steering]) {
            [unowned self] answer in
            gatedInput = nil
            // The message still runs, as the person sent it, and the thread says its hooks added nothing.
            let rows = answer["timedOut"] as? Bool == true ? [gates.timeoutNote("before this message ran")]
                : answer["messages"] as? [MuseFrame] ?? []
            if answer["action"] as? String == "handled" {
                // A blocked steer leaves the run it was meant for as it is.
                if !steering { try host(["type": "agent_start"]) }
                try say(rows)
                if !steering {
                    try host(["type": "agent_end"])
                    try host(["type": "agent_settled"])
                }
                try respond(frame)
            } else {
                try say(rows)
                keepForModel(rows)
                var passed = frame
                passed[Self.passed] = true
                // The turn may have ended while the hooks ran, and the run's end be waiting on its own gate.
                if settling != nil { return held.insert(passed, at: 0) }
                try deliver(passed)
            }
            try drain()
        }
        gatedInput = id
        try host(request)
    }

    /// Sends what waited behind a gate; a message that itself needs a gate holds the rest again.
    private func drain() throws {
        while gatedInput == nil, settling == nil, !held.isEmpty { try prompt(held.removeFirst()) }
    }

    /// The host's rows, in the thread.
    private func say(_ rows: [MuseFrame]) throws {
        for row in rows {
            var message = row
            message["role"] = "custom"
            message["timestamp"] = Date().timeIntervalSince1970 * 1000
            try finish(message)
        }
    }

    /// Rows the model reads with whatever it is sent next.
    private func keepForModel(_ rows: [MuseFrame]) {
        reports += AdapterGates.contextText(rows).map { Self.reportHeader + $0 }
    }

    /// What the session spent since the host was last told.
    private func spentSinceReport() -> Int {
        guard let total = (stats["tokens"] as? MuseFrame)?["total"] as? Int else { return 0 }
        let spent = reported.map { max(0, total - $0) } ?? 0
        reported = total
        return spent
    }

    /// Asks whether the run may end; a completed one a hook or the goal sends back goes on in another turn.
    func askSettle(stop: String, ending: MuseFrame) throws {
        let outcome = stop == "stop" ? stopSent ? "aborted" : "completed" : stop
        let (id, request) = gates.ask("settle_gate", ["outcome": outcome, "tokens": spentSinceReport()]) { [unowned self] answer in
            settling = nil
            let timedOut = answer["timedOut"] as? Bool == true
            let rows = timedOut ? [gates.timeoutNote("before the turn ended")] : answer["messages"] as? [MuseFrame] ?? []
            try say(rows)
            let back = AdapterGates.contextText(rows.filter { !AdapterGates.isHelperReport($0) }).joined(separator: "\n")
            if outcome == "completed", answer["continue"] as? Bool == true, !back.isEmpty {
                keepForModel(rows.filter(AdapterGates.isHelperReport))
                try submit(["type": "custom_message", "content": back, "message": back, Self.carried: true,
                            "streamingBehavior": "steer"], selection: nil)
                return try drain()
            }
            keepForModel(rows)
            // A turn Muse Code began meanwhile ends the run itself.
            if turn == nil { try endRun(ending) }
            try drain()
        }
        settling = (id, stop, ending)
        try host(request)
    }

    /// The host's end of the run, which can span several of Muse Code's turns.
    func endRun(_ ending: MuseFrame) throws {
        started = false
        stopSent = false
        try host(["type": "turn_end"])
        try host(ending)
        try host(["type": "agent_settled"])
    }

    private func deliver(_ frame: MuseFrame) throws {
        if frame["type"] as? String == "prompt", frame["workerReport"] as? Bool != true, let config = configuration.skillConfig,
           let text = frame["message"] as? String, text.contains("$") || text.contains("/skill:") {
            let selected: MuseSkills.Selection?
            do { selected = try MuseSkills(configuration.skillRoots).selection(text, in: config) }
            catch { return try respond(frame, error: (error as? MuseFailure)?.message ?? "Could not prepare the selected skill.") }
            if let selected, let session = history.nativeID {
                return try request("skill/list", ["sessionId": session]) { bridge, result, error in
                    let available = (result["skills"] as? [MuseFrame] ?? []).filter { $0["source"] as? String == "user" }
                    let selectors = Set(available.compactMap { $0["selector"] as? String })
                    guard bridge.history.nativeID == session, error == nil, selectors.contains(selected.selector) else {
                        return try bridge.respond(frame, error: "Muse Code couldn’t load the selected skill. Reattach it and retry.")
                    }
                    try bridge.submit(frame, selection: selected)
                }
            }
        }
        try submit(frame, selection: nil)
    }

    /// The person's words a question's field can't hold, as a message of their own to the running turn.
    func say(_ text: String, then: @escaping (MuseBridge, _ sent: Bool) throws -> Void) throws {
        try submit(["type": "prompt", "message": text, "streamingBehavior": "steer", Self.carried: true], selection: nil) {
            try then($0, $1 == nil)
        }
    }

    private func submit(_ frame: MuseFrame, selection: MuseSkills.Selection?, retry: Bool = false,
                        then: ((MuseBridge, _ error: String?) throws -> Void)? = nil) throws {
        let id = Self.commandID()
        let steering = turn != nil && frame["streamingBehavior"] as? String == "steer"
        let message = frame["message"] as? String ?? ""
        // A new run: a Stop from before it is not about it.
        if !started { stopSent = false }
        stoppedUntil = nil
        var input = [MuseFrame]()
        if let context = history.handoff { input.append(["type": "text", "text": context]) }
        // MSP has no system prompt to add to, and a design's block is long: a section goes with
        // the input once, then again only when it changes.
        let due = instructions.filter { !$0.value.isEmpty && sentInstructions[$0.key] != $0.value }
        for (_, text) in due.sorted(by: { $0.key < $1.key }) {
            input.append(["type": "text", "text": "[Shepherd instructions for this thread]\n" + text])
        }
        let context = reports
        for text in context { input.append(["type": "text", "text": text]) }
        // What a hook or the goal sent back reads after the thread's own words for it.
        let carried = frame[Self.carried] != nil
        if let selection {
            var arguments = input.compactMap { $0["text"] as? String }
            if !selection.words.isEmpty { arguments.append(selection.words) }
            var skill: MuseFrame = ["type": "skill", "source": "user", "selector": selection.selector]
            if !arguments.isEmpty { skill["arguments"] = arguments.joined(separator: "\n\n") }
            input = [skill]
        } else if !message.isEmpty { input.append(["type": "text", "text": message]) }
        for image in frame["images"] as? [MuseFrame] ?? [] {
            guard let mime = image["mimeType"] as? String, let data = image["data"] as? String else {
                return try respond(frame, error: "Invalid image.")
            }
            input.append(["type": "image", "mediaType": mime, "base64Data": data])
        }
        var fields: MuseFrame = ["commandId": id, "input": input]
        if !switchingModel, !needsEffortConfirmation, let thinking, modelEfforts?.contains(thinking) != false {
            fields["reasoningEffort"] = thinking == "off" ? "none" : thinking
        }
        if steering { fields["expectedTurnId"] = turn }
        else {
            fields["workspaceRoots"] = [configuration.cwd]
            if !message.isEmpty { fields["displayText"] = message }
        }
        let custom = frame["type"] as? String == "custom_message"
        if custom, !steering { fields["ifBusy"] = "queue" }
        reports.removeAll()
        sentInstructions.merge(due) { _, new in new }
        submissions[id] = frame
        if let selection { submissions[id]?["message"] = selection.transcript }
        try command(steering ? "turn/steer" : "turn/start", fields) { bridge, result, error in
            if error != nil {
                bridge.reports.insert(contentsOf: context, at: 0)
                for section in due.keys { bridge.sentInstructions.removeValue(forKey: section) }
                let outstanding = bridge.submissions.removeValue(forKey: id)
                // MSP rejected turn/start before accepting the command. Never replay
                // an accepted submission, a steer, or a request that Stop overtook.
                if error == Self.inputTooLarge, !retry, !steering, outstanding != nil, !bridge.stopSent,
                   !bridge.started, bridge.turn == nil, bridge.submissions.isEmpty, try bridge.history.reduceHandoff() {
                    try bridge.finish(["role": "custom", "customType": "muse-context", "display": true,
                                       "timestamp": Date().timeIntervalSince1970 * 1000,
                                       "content": [["type": "text", "text": "Muse Code rejected the context. Retrying once with local history excerpts. Full history is unchanged."]]])
                    return try bridge.submit(frame, selection: selection, retry: true, then: then)
                }
                // The run it was to carry on is over: its goal stops on the person.
                if carried, bridge.turn == nil {
                    var failed = bridge.assistant([], stop: "error")
                    failed["errorMessage"] = error
                    try bridge.finish(failed)
                    try bridge.askSettle(stop: "error", ending: ["type": "agent_end", "messages": [failed]])
                }
            } else if let turn = result["turnId"] as? String, bridge.submissions[id] != nil {
                if result["disposition"] as? String == "queued" {
                    if !custom { bridge.queued.append((turn, id, message)) }
                } else if bridge.turn == nil { bridge.turn = turn }
            }
            try bridge.respond(frame, error: error)
            try then?(bridge, error)
        }
    }
}
