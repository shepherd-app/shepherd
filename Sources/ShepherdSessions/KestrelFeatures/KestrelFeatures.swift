import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// What pi's Shepherd extensions do for a pi thread (`ask_user`, goals, hooks, titles), done by the host for a Kestrel
/// thread over Kestrel's own RPC: tools the host serves (`register_tools`), its gates (`set_tool_gate` with results,
/// `set_settle_gate`, `set_input_gate`), host messages (`custom_message`), commands it lists for the host
/// (`register_commands`) and one-off replies (`complete`). The thread's questions, goal and hook rows reach
/// `RPCThreadState` as pi's extensions' would, so every client shows them the same.
///
/// Runs on the session's queue. A hook's command, or a reply the host waits for, runs off it and comes back.
final class KestrelFeatures {
    /// Its section of the thread's instructions (deferred tools, the running goal), beside a Project's (`ProjectLiveContext`).
    static let instructionsSection = "thread"
    /// An adapter's harness takes the goal in a section of its own, which Antigravity is sent again with every turn.
    static let goalSection = "goal"
    /// What that section says once no goal runs: an adapter's harness keeps what it was sent in the conversation.
    static let goalWithdrawn = "No goal is active now. Earlier Shepherd goal instructions in this conversation no longer apply."
    /// A dialog's answer, as `extension_ui_response` carries it.
    enum DialogAnswer: Equatable {
        case value(String)
        case confirmed(Bool)
        case cancelled
    }

    let agentID: AgentID
    let sessionID: String
    let cwd: String
    let environment: [String: String]
    /// The harness these run for: Claude Code, Muse Code, Codex and Antigravity share them.
    var harness: String { environment["SHEPHERD_HARNESS_ENGINE"] ?? AgentEngine.kestrel.rawValue }
    /// Where the harness, or its adapter, can hold a run for the host's answer. `HarnessSupport` says which hooks
    /// that leaves out.
    enum Gate { case input, settle, tool }
    var holds: Set<Gate> {
        switch AgentEngine(rawValue: harness) {
        case .muse, .codex: !gated ? [] : toolGated ? [.input, .settle, .tool] : [.input, .settle]
        case .antigravity: gated ? [.input, .settle] : []
        default: [.input, .settle, .tool]
        }
    }
    /// Muse Code, Codex and Antigravity: an adapter sends the harness's own questions and approvals in a turn that stays
    /// open on them.
    var adapterAsks: Bool { [.muse, .codex, .antigravity].contains(AgentEngine(rawValue: harness)) }
    /// How a sentence names it.
    var harnessName: String {
        switch AgentEngine(rawValue: harness) {
        case .claude: "Claude Code"
        case .muse: "Muse Code"
        case .codex: "Codex"
        case .antigravity: "Antigravity"
        default: "Kestrel"
        }
    }
    let queue: DispatchQueue
    weak var session: RPCSession?
    weak var thread: RPCThreadState?
    /// A title for the thread (`KestrelNamer`): the name and whether a better one may follow.
    var onName: ((String, Bool) -> Void)?
    /// The answer to a remote MCP server's credential request (`KestrelMCPCredentials`); nil when the host signs the thread
    /// in to none.
    var mcpCredential: (@Sendable (JSONValue) async -> [String: JSONValue])?
    /// The other threads' names, so a title doesn't repeat one.
    var siblingNames: (() -> [String])?

    /// `ask_user` is offered: a person watches this thread (never an automation's run).
    let asks: Bool
    private(set) var hooks: KestrelHooks?
    private(set) var goal: KestrelGoal?
    weak var children: HostChildren?
    private(set) var namer: KestrelNamer?

    /// Kestrel is running a turn (`agent_start` … `agent_settled`).
    private(set) var running = false
    private var calls: [String: () -> Void] = [:]
    /// What each open call asked, so the build an update hands this thread to can wait for the same answer.
    private var asked: [String: Handoff.Call] = [:]
    /// Gates Kestrel waits on the host's answer to.
    private var gates: Set<String> = []
    /// Installed only for the exclusive RPC input lane of an interrupted worker.
    /// Capture the operation at gate entry; a later hook answer cannot borrow a new send's permission.
    struct InterruptedInput {
        let operation: UUID
        let cancellation: Progress
        let authorized: () -> Bool
    }
    var interruptedInput: InterruptedInput?
    /// Prompts Kestrel holds while their hooks run, by gate id: what each says, and what the thread's start added to it.
    struct HeldPrompt {
        var text: String
        var interrupted: InterruptedInput?
        var start: [KestrelRow] = []
    }
    private(set) var held: [String: HeldPrompt] = [:]
    private var dialogs: [String: (DialogAnswer) -> Void] = [:]
    /// The calls a PreToolUse hook's verdict is still wanted for, and a hook's ask about one while it waits on the person.
    /// Kestrel gives up on a call (a Codemode script's time ran out) without a word about its gate.
    private var deciding: Set<String> = []
    private var hookAsks: [String: (dialog: String, expired: () -> Void)] = [:]
    /// Questions the build before this one asked, open in the thread before anything here waits on them again (their pictures
    /// may still be read), and what a person answered in that time.
    private var carried: Set<String> = []
    private var early: [String: DialogAnswer] = [:]
    private var ended = false
    /// Counts runs stopped or settled, so a tool hook that outlived its run is told apart.
    private(set) var runsOver = 0
    /// False for a thread adopted from a build that gave its adapter no gates, which has none until it restarts.
    private var gated = true
    /// False for a Muse Code or Codex thread adopted from a build that hooked no tools, whose adapter still doesn't.
    private var toolGated = true

    /// `stateDirectory` keeps what the host remembers of a thread between its launches (a goal).
    init(agentID: AgentID, sessionID: String, cwd: String, environment: [String: String], userHome: String,
         stateDirectory: URL, queue: DispatchQueue) {
        self.agentID = agentID
        self.sessionID = sessionID
        self.cwd = cwd
        self.environment = environment
        self.queue = queue
        asks = environment[AskExtension.environmentKey] == "1"
        if let directory = environment[HooksExtension.environmentKey], !directory.isEmpty {
            hooks = KestrelHooks(features: self, settingsDirectory: URL(fileURLWithPath: directory, isDirectory: true),
                                 home: HookCatalog.home(fallback: userHome))
        }
        if environment[GoalExtension.environmentKey] == "1" {
            goal = KestrelGoal(features: self, file: KestrelGoal.file(stateDirectory: stateDirectory, sessionID: sessionID),
                               enabled: environment["SHEPHERD_GOALS_ENABLED"] == "1")
        }
        if environment["SHEPHERD_NEEDS_NAME"] == "1" {
            namer = KestrelNamer(features: self, models: environment["SHEPHERD_TEXT_GENERATION_MODELS"] ?? "",
                                 threadModel: environment["SHEPHERD_MODEL"])
        }
    }

    /// Whether an automation runs it (nobody answers there).
    var unattended: Bool {
        environment["SHEPHERD_AUTOMATION"] == "1" || (environment["SHEPHERD_PROJECT_CONTEXT"].map { !$0.isEmpty } ?? false)
    }

    // MARK: - Tools

    /// The tools the host serves for these features, offered with Shepherd's others.
    var tools: [RPCHostTool] {
        var tools: [RPCHostTool] = []
        if asks { tools.append(KestrelAsk.tool) }
        if goal != nil { tools += KestrelGoal.tools }
        if let hooks, hooks.proposes { tools.append(hooks.proposal) }
        return tools
    }

    func handlesTool(_ name: String) -> Bool {
        tools.contains { $0.name == name } || (name == KestrelDeferred.describeTool.name && !deferred.isEmpty)
    }

    /// Runs one of its tools; the answer goes back under `id` unless the call is cancelled first.
    func call(id: String, name: String, arguments: JSONValue?, tested: [String: JSONValue]? = nil) {
        let arguments = arguments ?? .object([:])
        let answer: (String, Bool) -> Void = { [weak self] text, isError in
            guard let self, self.calls.removeValue(forKey: id) != nil else { return }
            self.asked[id] = nil
            self.session?.send(.toolResponse(id: id, content: [.text(text)], isError: isError))
        }
        calls[id] = {}
        asked[id] = Handoff.Call(id: id, name: name, arguments: arguments)
        switch name {
        case KestrelAsk.tool.name: KestrelAsk.call(id: id, arguments: arguments, features: self, answer: answer)
        case KestrelHooks.proposeTool.name: hooks?.propose(id: id, arguments: arguments, tested: tested, answer: answer)
        case KestrelDeferred.describeTool.name:
            let (text, isError) = describe(arguments)
            answer(text, isError)
        default:
            if let goal, let result = goal.callTool(name, arguments: arguments) { answer(result.text, result.isError) }
            else { answer("Unknown tool: \(name)", true) }
        }
    }

    /// Kestrel no longer waits for `id`: what it waits on goes, and its answer is dropped.
    func cancel(id: String) {
        asked[id] = nil
        calls.removeValue(forKey: id)?()
        // A proposal's test is asked about under the host call's own id.
        endCalls { $0 == id }
    }

    /// A PreToolUse hook runs for `callID`.
    func hookDeciding(_ callID: String) { deciding.insert(callID) }

    /// Its verdict is given.
    func hookDecided(_ callID: String) {
        deciding.remove(callID)
        hookAsks[callID] = nil
    }

    /// A hook's ask about `callID`; `expired` instead, or later, when the call ends before anyone answers.
    func askAboutCall(_ callID: String, title: String, options: [String], expired: @escaping () -> Void,
                      reply: @escaping (DialogAnswer) -> Void) {
        guard deciding.contains(callID) else { expired(); return }
        let dialog = "hook-ask-\(UUID().uuidString)"
        hookAsks[callID] = (dialog, expired)
        openDialog(id: dialog, method: "select", title: title, options: options, reply: reply)
    }

    private func endCalls(where ended: (String) -> Bool) {
        for callID in deciding.filter(ended) {
            deciding.remove(callID)
            // With none, the hook still runs: its ask finds the call gone.
            guard let ask = hookAsks.removeValue(forKey: callID) else { continue }
            withdrawDialog(id: ask.dialog)
            ask.expired()
        }
    }

    /// Whether Kestrel still waits for `id`'s answer.
    func isWaiting(_ id: String) -> Bool { calls[id] != nil }

    /// A proposed hook's test is done: its card now waits on the person.
    func tested(_ id: String, _ result: [String: JSONValue]) { asked[id]?.tested = result }

    /// What a cancelled call stops: run when Kestrel gives up on `id`.
    func onCancel(_ id: String, _ stop: @escaping () -> Void) {
        guard calls[id] != nil else { return }
        calls[id] = stop
    }

    // MARK: - Deferred tools and what the model is told

    /// Settings ▸ Agents ▸ Load rarely used tools on demand: Shepherd's tools of these families stay out of every request
    /// and are called from Codemode scripts instead, as pi's are with codemode on.
    private(set) var deferred: [String: KestrelDeferred.Family] = [:]
    private var deferredDefinitions: [String: RPCHostTool] = [:]
    private var goalToolsShown = false
    private var goalReminder = ""
    private var sentHidden: Set<String>?
    private var sentInstructions: String?
    private var sentGoal: String?
    /// The conversation may hold a goal's instructions.
    private var goalSaid = false

    /// Shepherd's tools as Kestrel is offered them: deferred ones marked for Codemode (`SHEPHERD_DEFER_TOOLS`), with the
    /// tool that tells a script a deferred tool's arguments.
    func offered(_ list: [RPCHostTool]) -> [RPCHostTool] {
        guard environment["SHEPHERD_DEFER_TOOLS"] == "1" else { return list }
        var out: [RPCHostTool] = []
        // Computer use's tools are its driver's own: the ones the list has beyond what the environment alone offers.
        let own = Set(tools.map(\.name))
        let baseline = Set(ShepherdTools.available(environment: environment, computerUseTools: []).map(\.name))
        for var tool in list {
            let computer = environment["SHEPHERD_COMPUTER_USE"] != nil && !baseline.contains(tool.name) && !own.contains(tool.name)
            if let family = computer ? KestrelDeferred.computer : KestrelDeferred.family(of: tool.name, environment: environment),
               KestrelDeferred.scriptable(tool.name) {
                deferred[tool.name] = family
                deferredDefinitions[tool.name] = tool
                tool.codemode = true
                // Only audited snapshots and lookups. No inference from user-supplied schemas,
                // browser/desktop tools, or names like "read" that might consume pending input.
                if !computer {
                    switch tool.name {
                    case "app_list", "agent_list", "automation_list", "loop_list", "loop_read",
                         "project_list_files", "project_read_file", "project_list_spaces", "project_list_prs", "project_pr_status",
                         "design_list", "design_read", "board_search", "comment_list", "system_read":
                        tool.parallelRead = true
                    default: break
                    }
                }
            }
            out.append(tool)
        }
        if !deferred.isEmpty { out.append(KestrelDeferred.describeTool) }
        return out
    }

    /// What this build offers and tells the model may differ from what the one that handed the thread over last sent.
    /// Only what changed is sent.
    func republish() {
        publishTools()
        publishInstructions()
    }

    /// What the model is not offered now: the deferred tools, and a goal's tools while no goal runs.
    private func publishTools() {
        // An adapter's harness lists Shepherd's tools once, as it opens, so none is hidden; a goal tool says when
        // there is no goal.
        guard !adapterAsks else { return }
        var hidden = Set(deferred.keys)
        if !deferred.isEmpty { hidden.insert(KestrelDeferred.describeTool.name) }
        if goal != nil, !goalToolsShown { hidden.formUnion(KestrelGoal.tools.map(\.name)) }
        guard hidden != sentHidden else { return }
        sentHidden = hidden
        send("set_hidden_tools", ["names": .array(hidden.sorted().map(JSONValue.string))])
    }

    /// The goal's tools are offered while a goal runs.
    func showGoalTools(_ shown: Bool) {
        goalToolsShown = shown
        publishTools()
    }

    /// The running goal, as the model reads it in its instructions; "" for none.
    func setGoalReminder(_ text: String) {
        goalReminder = text
        publishInstructions()
    }

    /// A saved goal's conversation may still hold its instructions.
    func goalWasSaid() { goalSaid = true }

    private func publishInstructions() {
        if adapterAsks { publishGoal() }
        let orchestrator = environment[OrchestratorExtension.environmentKey] == "1" ? OrchestratorExtension.spec.instructions : ""
        let text = [orchestrator, KestrelDeferred.line(deferred), adapterAsks ? "" : goalReminder].filter { !$0.isEmpty }.joined(separator: "\n\n")
        guard text != sentInstructions else { return }
        sentInstructions = text
        // Its own section: the Project's live context is another (`ProjectLiveContext`), so neither overwrites the other.
        send("set_instructions", ["text": .string(text), "section": .string(KestrelFeatures.instructionsSection)])
    }

    private func publishGoal() {
        if !goalReminder.isEmpty { goalSaid = true }
        let text = goalReminder.isEmpty && goalSaid ? Self.goalWithdrawn : goalReminder
        guard text != sentGoal ?? "" else { return }
        sentGoal = text
        send("set_instructions", ["text": .string(text), "section": .string(Self.goalSection)])
    }

    /// `describe_tool`: a deferred tool's description and arguments, for a script about to call it.
    private func describe(_ arguments: JSONValue) -> (String, Bool) {
        guard let name = arguments["name"]?.stringValue, let tool = deferredDefinitions[name] else {
            return ("No deferred tool by that name. Deferred tools: \(deferred.keys.sorted().joined(separator: ", ")).", true)
        }
        let schema = (try? JSONEncoder().encode(tool.parameters)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        return ("\(tool.name): \(tool.description)\nArguments (JSON Schema): \(schema)\nCall it from a script: await tools.\(tool.name)({...})", false)
    }

    // MARK: - Starting and ending

    /// Before the thread's first prompt: Kestrel's gates and the commands the host runs, then what a thread's start runs.
    func start() {
        if goal != nil {
            send("register_commands", ["commands": .array([
                .object(["name": .string("goal"), "description": .string(KestrelGoal.commandDescription)]),
            ])])
        }
        publishTools()
        publishInstructions()
        if holds.contains(.settle) { send("set_settle_gate", ["enabled": .bool(true)]) }
        if holds.contains(.input) { send("set_input_gate", ["enabled": .bool(true)]) }
        if holds.contains(.tool), hooks != nil {
            send("set_tool_gate", ["enabled": .bool(true), "results": .bool(true), "scriptShell": .bool(true)])
        }
        goal?.restore()
        hooks?.sessionStart()
    }

    /// The thread's process ended.
    func end() {
        guard !ended else { return }
        ended = true
        for stop in calls.values { stop() }
        calls.removeAll()
        let open = dialogs
        dialogs.removeAll()
        for answer in open.values { answer(.cancelled) }
        goal?.shutdown()
        hooks?.sessionEnd()
    }

    // MARK: - Handing over to another build

    /// These features' part of a live thread, as an update hands it to the next build (`HostHandoff`).
    struct Handoff: Codable {
        /// A tool call waiting on a person's answer.
        struct Call: Codable { var id: String; var name: String; var arguments: JSONValue; var tested: [String: JSONValue]? }

        var running: Bool
        var calls: [Call]
        var goal: KestrelGoal.Handoff?
        var hooks: KestrelHooks.Handoff?
        var namer: KestrelNamer.Handoff?
        var goalToolsShown: Bool
        var goalReminder: String
        var sentHidden: Set<String>?
        var sentInstructions: String?
        var contextWindow: Int?
        /// The adapter was given its gates; nil from a build that gave an adapter none.
        var gated: Bool?
        /// The adapter hooks tools; nil from a build where none did, false once the thread has said so.
        var toolGated: Bool?
        var goalSaid: Bool?
        var sentGoal: String?
    }

    /// Why they can't be handed over right now, nil when they can: a hook, a title or a sign-in this process is answering
    /// with. A question that waits on a person is carried, not waited for.
    var handoffBlocker: String? {
        if hooks?.isRunning == true || !gates.isEmpty || interruptedInput != nil { return "running a hook" }
        if namer?.isNaming == true { return "naming itself" }
        // A call that opened no question yet is still doing something of its own.
        return calls.keys.contains { id in !dialogs.keys.contains { $0.hasSuffix(id) } } ? "running a tool" : nil
    }

    var handoff: Handoff {
        Handoff(running: running, calls: Array(asked.values), goal: goal?.handoff, hooks: hooks?.handoff, namer: namer?.handoff,
                goalToolsShown: goalToolsShown, goalReminder: goalReminder, sentHidden: sentHidden, sentInstructions: sentInstructions,
                contextWindow: contextWindow, gated: gated, toolGated: toolGated,
                goalSaid: goalSaid, sentGoal: sentGoal)
    }

    /// The questions an adopted thread shows from its first moment, before `adopt`: an answer to one is kept for it.
    func carry(questions: [String]) { carried.formUnion(questions) }

    /// Takes up a thread a previous build served, in place of `start()`: Kestrel already has the gates, commands and tools.
    /// Its thread's dialogs are back (`RPCThreadState.adopt`), so a question waits for its answer without being asked again.
    func adopt(_ saved: Handoff) {
        running = saved.running
        goalToolsShown = saved.goalToolsShown
        goalReminder = saved.goalReminder
        sentHidden = saved.sentHidden
        sentInstructions = saved.sentInstructions
        sentGoal = saved.sentGoal
        goalSaid = saved.goalSaid ?? false
        contextWindow = saved.contextWindow
        gated = !adapterAsks || saved.gated == true
        let hooksTools = [.muse, .codex].contains(AgentEngine(rawValue: harness))
        toolGated = !hooksTools || saved.toolGated == true
        // Once: what is handed on from here says it was told. Later, when the thread reads its pipe again.
        if hooksTools, saved.toolGated == nil, let hooks { later { hooks.toolsNeedRestart() } }
        if let goal, let kept = saved.goal { goal.adopt(kept) }
        if let hooks, let kept = saved.hooks { hooks.adopt(kept) }
        if let namer, let kept = saved.namer { namer.adopt(kept) }
        for call in saved.calls { self.call(id: call.id, name: call.name, arguments: call.arguments, tested: call.tested) }
    }

    // MARK: - Events

    /// A request Kestrel waits on the host's answer to (`RPCEvent.harnessRequest`).
    func handle(kind: String, id: String, fields: JSONValue) {
        if kind == "compaction_hook" {
            let trigger = fields["trigger"]?.stringValue
            hooks?.observe(fields["phase"]?.stringValue == "start" ? .compactionStart(reason: trigger)
                : .compactionEnd(reason: trigger, result: RPCCompactionResult(), aborted: false, willRetry: false, errorMessage: nil))
            return
        }
        // Nothing waits on this one: the call's hook left, so its question goes too.
        if kind == "tool_gate_lost" {
            hooks?.lost(fields["toolName"]?.stringValue ?? "", fields["arguments"] ?? .object([:]),
                        blocked: fields["blocked"]?.boolValue == true)
            let callID = fields["toolCallId"]?.stringValue ?? ""
            endCalls { $0 == callID }
            return
        }
        gates.insert(id)
        switch kind {
        case "tool_gate":
            guard let hooks else { respond("tool_gate", id: id, ["action": .string("allow")]); return }
            let run = runsOver
            hooks.beforeTool(name: fields["toolName"]?.stringValue ?? "", callID: fields["toolCallId"]?.stringValue ?? "",
                             arguments: fields["arguments"] ?? .object([:])) { [weak self] verdict in
                var answer: [String: JSONValue] = ["action": .string(verdict.allowed ? "allow" : "deny")]
                if let reason = verdict.reason { answer["reason"] = .string(reason) }
                if let arguments = verdict.arguments { answer["arguments"] = arguments }
                self?.respond("tool_gate", id: id, answer)
                // A Stop that came too late for its own run must not end the next one.
                if verdict.stop, self?.runsOver == run { self?.session?.send(.abort) }
            }
        case "tool_result":
            guard let hooks else { respond("tool_result", id: id, [:]); return }
            let run = runsOver
            hooks.afterTool(name: fields["toolName"]?.stringValue ?? "", callID: fields["toolCallId"]?.stringValue ?? "",
                            arguments: fields["arguments"] ?? .object([:]), content: fields["content"]?.stringValue ?? "",
                            isError: fields["isError"]?.boolValue ?? false) { [weak self] content, stop in
                self?.respond("tool_result", id: id, content.map { ["content": .string($0)] } ?? [:])
                if stop, self?.runsOver == run { self?.session?.send(.abort) }
            }
        case "settle_gate":
            let outcome = fields["outcome"]?.stringValue ?? "completed"
            // As pi's extensions run in order: the goal first; a hook's Stop only when the goal didn't carry the run on.
            // An adapter whose messages carry no usage says what the run spent here.
            if let tokens = fields["tokens"]?.countValue { goal?.spend(tokens) }
            let decision = goal?.beforeSettle(outcome: outcome) ?? KestrelGoal.Settle()
            guard !decision.continues, let hooks else {
                settle(id, messages: decision.messages, continues: decision.continues)
                return
            }
            hooks.stop(outcome: outcome) { [weak self] messages, continues in
                self?.settle(id, messages: decision.messages + messages, continues: continues)
            }
        case "input_gate":
            let text = fields["text"]?.stringValue ?? ""
            let streaming = fields["isStreaming"]?.boolValue ?? running
            let interrupted = interruptedInput
            let allowed = { [weak self] in
                guard let self else { return false }
                guard let interrupted else { return true }
                guard self.interruptedInput?.operation == interrupted.operation,
                      self.thread?.dispatches.contains(where: { $0.id == interrupted.operation && $0.text == text }) == true,
                      interrupted.authorized() else {
                    interrupted.cancellation.cancel()
                    self.held[id] = nil
                    self.respond("input_gate", id: id, ["action": .string("handled"), "messages": .array([])])
                    return false
                }
                return true
            }
            guard allowed() else { return }
            let carryOn: ([KestrelRow]) -> Void = { [weak self] rows in
                guard let self else { return }
                self.goal?.userMessage(text, streaming: streaming)
                // A follow-up ("continue") that carries a goal on after a relaunch is no objective: the goal is.
                if let objective = self.goal?.workingObjective { self.namer?.opening(objective, isGoal: true) }
                else { self.namer?.opening(text) }
                // If the queued prompt really runs, include held results with it instead of waking again later.
                let batch = streaming ? [] : self.children?.continuationNotices(forNewInput: true) ?? []
                let input = self.withNotices(batch, before: rows)
                let fields: [String: JSONValue] = ["action": .string("continue"), "messages": .array(input.map(\.json))]
                self.gates.remove(id)
                if self.session?.send(.harness(type: "input_gate_response", fields: fields), id: id) != true, !batch.isEmpty {
                    self.respond("input_gate", id: id, ["action": .string("continue"), "messages": .array(rows.map(\.json))])
                }
            }
            guard let hooks else { carryOn([]); return }
            held[id] = HeldPrompt(text: text, interrupted: interrupted)
            hooks.afterStart { [weak self] start in
                guard let self, self.held[id] != nil, allowed() else { return }
                self.held[id]?.start = start
                self.hooks?.prompt(text) { [weak self] rows, handled in
                    // Gone: Stop answered this prompt while its hooks still ran.
                    guard let self, self.held.removeValue(forKey: id) != nil, allowed() else { return }
                    guard handled else { carryOn(start + rows); return }
                    interrupted?.cancellation.cancel()
                    // Kestrel only shows a handled prompt's rows; what the thread's start added stays the model's to read.
                    self.post(start, deliverAs: self.running ? "context" : nil)
                    self.respond("input_gate", id: id, ["action": .string("handled"), "messages": .array(rows.map(\.json))])
                }
            }
        case "mcp_credential":
            // A remote MCP server's sign-in, which may need pi's renewal: never on the session's queue.
            guard let answer = mcpCredential else {
                respond(kind, id: id, ["error": .string("failed"), "message": .string("Shepherd doesn't sign this thread in to MCP servers.")])
                return
            }
            let queue = self.queue
            Task.detached { [weak self] in
                let reply = await answer(fields)
                queue.async { self?.respond("mcp_credential", id: id, reply) }
            }
        default:
            respond(kind, id: id, [:])
        }
    }

    /// Stop while a prompt waits on its hooks. Kestrel's abort lets a held prompt through, so each is answered `handled`
    /// ahead of the abort and goes back to the thread's queue. A start hook still running posts its own rows when it ends.
    private func stopHeld() {
        guard !held.isEmpty else { return }
        hooks?.stopWaiting()
        let stopped = held
        held.removeAll()
        for (id, prompt) in stopped {
            post(prompt.start, deliverAs: running ? "context" : nil)
            respond("input_gate", id: id, ["action": .string("handled"), "messages": .array([])])
            // A recovery prompt is never personal input to replay on a later explicit resume.
            if let interrupted = prompt.interrupted { interrupted.cancellation.cancel() }
            else { thread?.reclaimHeld(prompt.text) }
        }
    }

    private func withNotices(_ batch: [HostChildren.Notice], before messages: [KestrelRow]) -> [KestrelRow] {
        var rows = messages
        if !batch.isEmpty {
            rows.insert(KestrelRow(customType: "shepherd-child", content: HostChildren.compose(batch), display: false,
                                   details: .object(["backgroundReport": .bool(true),
                                                     "childReceipts": .array(batch.map { .string($0.token.uuidString) })])), at: 0)
        }
        return rows
    }

    /// A goal or Stop hook can keep the same run alive for many passes, without agent_settled.
    /// Give that pass the pending results rather than starting a competing turn.
    private func settle(_ id: String, messages: [KestrelRow], continues: Bool) {
        let batch = continues ? children?.continuationNotices() ?? [] : []
        let rows = withNotices(batch, before: messages)
        let fields: [String: JSONValue] = ["messages": .array(rows.map(\.json)), "continue": .bool(continues)]
        // A successful pipe write is not a receipt. Kestrel emits the custom message
        // on its run stream once it has actually joined the conversation.
        gates.remove(id)
        if session?.send(.harness(type: "settle_gate_response", fields: fields), id: id) != true, !batch.isEmpty {
            // The combined frame was too large. Leave the notices queued and let this run settle.
            respond("settle_gate", id: id, ["messages": .array([]), "continue": .bool(false)])
        }
    }

    /// Every other event, before the thread reads it.
    func observe(_ event: RPCEvent) {
        switch event {
        case .agentStart:
            running = true
        case .agentSettled:
            running = false
            runsOver += 1
            endCalls { _ in true }
        // A Codemode script's calls are named "<the script's call>.<n>" and end with it.
        case .toolExecutionEnd(let id, _, _, _, _):
            endCalls { $0 == id || $0.hasPrefix(id + ".") }
        default:
            break
        }
        goal?.observe(event)
        hooks?.observe(event)
        namer?.observe(event)
    }

    /// A command the thread sends that these features answer instead of Kestrel: a dialog of theirs, a goal command.
    func intercept(_ command: RPCCommand, answer: @escaping (RPCResponse) -> Void) -> Bool {
        switch command {
        case .extensionUIResponse(let id, let value, let confirmed, let cancelled, _):
            guard let reply = dialogs.removeValue(forKey: id) else {
                guard carried.contains(id) else { return false }
                early[id] = cancelled == true ? .cancelled : confirmed.map { .confirmed($0) } ?? value.map { .value($0) } ?? .cancelled
                return true
            }
            if cancelled == true { reply(.cancelled) }
            else if let confirmed { reply(.confirmed(confirmed)) }
            else { reply(value.map(DialogAnswer.value) ?? .cancelled) }
            return true
        case .prompt(let message, _, _):
            guard let goal, let result = goal.command(message) else { return false }
            if let failure = result {
                // As pi reports a command that threw: the thread hears it before the prompt's answer.
                thread?.handle(.extensionError(extensionPath: "command:shepherd-goal", event: "command", error: failure))
            }
            answer(RPCResponse(command: "prompt", success: true))
            return true
        case .abort:
            runsOver += 1
            stopHeld()
            return false
        default:
            return false
        }
    }

    // MARK: - Context

    private var contextWindow: Int?

    /// The thread's model changed: describe its pictures or not, and compact against its window.
    func contextChanged(_ context: KestrelLaunch.Context) {
        contextWindow = context.contextWindow
        send("set_image_describer", ["candidates": .array(context.describers.compactMap { entry in
            guard let colon = entry.firstIndex(of: ":") else { return nil }
            return .object(["provider": .string(String(entry[..<colon])), "model": .string(String(entry[entry.index(after: colon)...]))])
        })])
        compactAt(context.compactAtPercent)
    }

    /// Settings ▸ Agents ▸ Compact at, from the next run; nil is Kestrel's own share.
    func compactAt(_ percent: Int?) {
        var fields: [String: JSONValue] = [:]
        if let percent { fields["percent"] = .number(Double(percent)) }
        if let contextWindow { fields["contextWindow"] = .number(Double(contextWindow)) }
        send("set_compaction", fields)
    }

    // MARK: - Talking to Kestrel and the thread

    func send(_ type: String, _ fields: [String: JSONValue], id: String? = nil) {
        session?.send(.harness(type: type, fields: fields), id: id)
    }

    func respond(_ kind: String, id: String, _ fields: [String: JSONValue]) {
        gates.remove(id)
        send(kind + "_response", fields, id: id)
    }

    /// A row in the thread, as a pi extension's custom message: shown, and read by the model when `context` says.
    func post(_ rows: [KestrelRow], triggerTurn: Bool = false, deliverAs: String? = nil) {
        for row in rows {
            var fields = row.json.objectFields
            if triggerTurn { fields["triggerTurn"] = .bool(true) }
            if let deliverAs { fields["deliverAs"] = .string(deliverAs) }
            send("custom_message", fields)
        }
    }

    /// One reply from the thread's model outside the conversation (`complete`); nil when it has none.
    static func complete(session: RPCSession?, prompt: String, systemPrompt: String, model: String?, tools: [RPCHostTool] = [],
                         timeout: TimeInterval = 60, completion: @escaping (JSONValue?) -> Void) {
        guard let session else { completion(nil); return }
        var fields: [String: JSONValue] = ["prompt": .string(prompt), "systemPrompt": .string(systemPrompt)]
        if let model { fields["model"] = .string(model) }
        if !tools.isEmpty {
            fields["tools"] = .array(tools.map { .object(["name": .string($0.name), "description": .string($0.description), "parameters": $0.parameters]) })
        }
        session.request(.harness(type: "complete", fields: fields), timeout: timeout) { result in
            guard case .success(let response) = result, response.success, case .json(let data)? = response.payload else { completion(nil); return }
            completion(data)
        }
    }

    /// Opens a question in the thread, as pi's `ctx.ui.*` does; `reply` hears how it ended.
    func openDialog(id: String, method: String, title: String, options: [String]? = nil, placeholder: String? = nil,
                    reply: @escaping (DialogAnswer) -> Void) {
        guard !ended, let thread else { reply(.cancelled); return }
        carried.remove(id)
        if let answer = early.removeValue(forKey: id) {
            later { reply(answer) }
            return
        }
        dialogs[id] = reply
        // Asked by the build that handed this thread over, and still open.
        guard !thread.dialogs.contains(where: { $0.id == id }) else { return }
        thread.handle(.extensionUIRequest(RPCExtensionUIRequest(id: id, method: method, title: title, options: options,
                                                                placeholder: placeholder)))
        hooks?.notify(reason: "question", message: String(title.split(separator: "\n", maxSplits: 1).first ?? ""))
    }

    /// Takes a question back that no one answered: the thread stops showing it.
    func withdrawDialog(id: String) {
        guard dialogs.removeValue(forKey: id) != nil else { return }
        thread?.withdrawDialog(id: id)
    }

    func ui(_ request: RPCExtensionUIRequest) {
        thread?.handle(.extensionUIRequest(request))
    }

    /// Runs its body on the session's queue, holding these features until it returns, or not at all once they are gone.
    /// The hooks, goal and namer read them unowned, and their thread can be let go on another queue while a body runs.
    var later: (@escaping () -> Void) -> Void {
        return { [weak self, queue] body in
            queue.async {
                guard let self else { return }
                withExtendedLifetime(self) { body() }
            }
        }
    }

    /// Runs `work` off the session's queue and hands its result back on it (`later`).
    func offQueue<T>(_ work: @escaping () -> T, then: @escaping (T) -> Void) {
        let later = self.later
        DispatchQueue.global(qos: .userInitiated).async {
            let value = work()
            later { then(value) }
        }
    }
}

/// A row a feature adds to the thread: pi's custom message (`customType`, `content`, `display`, `details`), and whether
/// the model reads it.
struct KestrelRow: Equatable {
    var customType: String
    var content: String
    var display: Bool = true
    var details: JSONValue? = nil
    var context: Bool = true

    var json: JSONValue {
        var fields: [String: JSONValue] = ["customType": .string(customType), "content": .string(content),
                                           "display": .bool(display), "context": .bool(context)]
        if let details { fields["details"] = details }
        return .object(fields)
    }
}

extension JSONValue {
    var objectFields: [String: JSONValue] {
        if case .object(let fields) = self { return fields }
        return [:]
    }
}
