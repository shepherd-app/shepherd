import Darwin
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// Why an Orchestrator turn produced no answer.
enum OrchestratorTurnFailure: Error, Equatable, CustomStringConvertible {
    /// A turn for this agent is still running (or draining): one subprocess per agent.
    case busy
    /// `OrchestratorRunner.stop` ended the turn.
    case stopped
    /// pi asked a question only a person can answer. Nobody can here, so the turn is cancelled.
    case consentRequested(String)
    /// The model's provider reported this instead of an answer.
    case provider(String)
    /// pi refused or never took the prompt.
    case rejected(String)
    /// The owner must retain the workspace reservation until an exit is confirmed.
    case exitUnconfirmed
    /// pi never acknowledged the prompt.
    case timeout
    /// pi exited without finishing the turn. Only standalone fixtures may include stderr.
    case exited(code: Int32?, detail: String)

    /// Summaries travel with every queue listing. Don't copy a provider's HTTP body into them.
    var scheduleReason: String {
        switch self {
        case .provider(let message):
            if message.contains("Authentication failed for ") || message.contains("invalid_grant") ||
                message.contains("OAuth refresh failed") || message.contains("sign-in connection") {
                return "Authentication failed. Check provider sign-in on the host, then retry this assignment."
            }
            return "Provider request failed. Open the conversation for details."
        case .consentRequested: return "A decision is required. Open the conversation for details."
        case .rejected: return "Prompt refused. Check the model and reasoning level, then retry."
        case .exited: return "Process exited. Check the model, provider extension and sign-in on the host."
        case .busy, .stopped, .exitUnconfirmed, .timeout: return description
        }
    }

    var description: String {
        switch self {
        case .busy: "This agent's previous turn is still finishing."
        case .stopped: "The turn was stopped."
        case .consentRequested(let title): "The agent asked for a decision no person can give a background turn: \(title)"
        case .provider(let message): message
        case .rejected(let message): "pi did not take the prompt: \(message)"
        case .timeout: "pi did not acknowledge the prompt in time."
        case .exitUnconfirmed: "The process did not confirm exit. The outcome is unknown."
        case .exited(let code, let detail):
            "pi exited (\(code.map(String.init) ?? "signal")) before the turn finished" + (detail.isEmpty ? "." : ": \(detail)")
        }
    }
}

/// What an Orchestrator turn starts and reads, with no process involved.
enum OrchestratorTurn {
    static let leadRole = "lead"
    static let engineerRole = "engineer"
    static let roleKey = "SHEPHERD_ORCHESTRATOR_ROLE"

    /// pi's dialog methods: each waits for an `extension_ui_response`. Everything else
    /// (`notify`, `setStatus`, `setWidget`, `setTitle`, `set_editor_text`) is one-way.
    static func isDialog(_ request: RPCExtensionUIRequest) -> Bool {
        ["select", "confirm", "input", "editor"].contains(request.method)
    }

    /// The line and environment of one turn: Shepherd's pi resuming `session` in `cwd`, with the
    /// Orchestrator extension at `extensionPath` as the only extension and no pi MCP.
    ///
    /// A lead has no built-in tools, so it acts only through the extension's tools (the
    /// Project coordinator's launch, which also leaves out context files and project
    /// configuration). An engineer has pi's coding tools and a space's own configuration
    /// (the user's home folder excepted), as any thread does.
    ///
    /// `thinking` and `model` start a fresh session; a resumed one keeps its own (`PiLaunch.agent`), so a turn that
    /// must change them says so over RPC (`OrchestratorRunner.start(reassert:)`). `serviceTier` raises only the
    /// lead's own requests: a raised tier loads the service tier extension beside the Orchestrator's, nothing else.
    static func command(home: PiHome, agent: AgentID, session: String, cwd: String, model: String?, thinking: String? = nil,
                        serviceTier: ServiceTier? = nil, lead: Bool,
                        socket: String, extensionPath: String) throws -> SessionCommand {
        var line = try PiLaunch.agent(home: home, cwd: cwd, sessionID: session, model: model, thinking: thinking, extensions: [],
                                      untrustedProject: PiLaunch.isHomeFolder(cwd, userHome: home.userHome), coordinator: lead, privateAssignment: !lead)
        // `coordinator` already says `--no-extensions`; an engineer's launch must too, so nothing
        // pi discovers (the pi home's extensions, a project's) loads beside the one it is given.
        if !lead { line.script += " --no-extensions" }
        line.script += " --no-mcp -e \(PiLaunch.quoted(extensionPath))"
        var env = [
            "SHEPHERD_AGENT_ID": agent.rawValue,
            "SHEPHERD_SOCKET": socket,
            roleKey: lead ? leadRole : engineerRole,
        ]
        if lead, let serviceTier, serviceTier != .standard {
            line.script += " -e \(PiLaunch.quoted(ServiceTierExtension.path(in: home)))"
            env.merge(ServiceTierExtension.environment(for: agent, in: home)) { _, value in value }
        }
        return SessionCommand(argv: line.argv, env: env)
    }

    /// The turn's answer: the text of the last assistant message `agent_end` carried (or, when it carried
    /// none, the last one seen finishing). A provider error or an aborted reply is a failure, not text.
    static func answer(messages: [RPCMessage], fallback: RPCMessage?) -> Result<String, OrchestratorTurnFailure> {
        guard let message = messages.last(where: { $0.role == "assistant" }) ?? fallback else { return .success("") }
        switch message.stopReason {
        case "error":
            let reason = message.errorMessage.flatMap { $0.isEmpty ? nil : $0 } ?? "The provider returned an error."
            return .failure(.provider(reason))
        case "aborted":
            return .failure(.stopped)
        default:
            let text = message.content.compactMap { block -> String? in
                if case .text(let text) = block { return text }
                return nil
            }.joined()
            return .success(text)
        }
    }
}

/// Only visible assistant prose enters the viewer stream. In particular, an engineer's
/// `message_start(user)` is a host-generated launch prompt, not a transcript entry.
struct OrchestratorAssistant {
    private var raw = RPCMessage(role: "assistant", content: [])
    private var bytes = 0
    private var acceptsUpdates = true

    mutating func start(_ message: RPCMessage) {
        self = Self()
        acceptsUpdates = message.role == "assistant"
    }

    mutating func update(_ delta: RPCAssistantDelta) -> Bool {
        guard acceptsUpdates, ["text_start", "text_delta", "text_end"].contains(delta.type),
              let index = delta.contentIndex, (0..<1024).contains(index) else { return false }
        // Limit only the transient preview. The authoritative reply is paged in full at settle.
        let size = (delta.delta?.utf8.count ?? 0) + (delta.content?.utf8.count ?? 0)
        guard bytes + size <= 64 * 1024 else { return false }
        bytes += size
        RPCThreadState.apply(delta, to: &raw)
        return true
    }

    var text: String {
        raw.content.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined()
    }
}

/// Runs one Orchestrator turn at a time per agent, each in a fresh `pi --mode rpc` that resumes the
/// agent's session and exits when the turn has settled. Either role loads only the Orchestrator
/// extension (`OrchestratorExtension`), which speaks for the agent from this subprocess (`owns`).
///
/// Confined to `queue`, the server's: `start`, `stop` and `owns` run on it, and every `completion`
/// is called on it, once, and only after the subprocess has exited (or was abandoned after its
/// kill timed out), so the next turn never resumes a session file a leftover pi still writes.
///
/// Each assignment has its own pi session directory. A lead uses the regular folder for its cwd.
final class OrchestratorRunner: @unchecked Sendable {
    private final class Run: @unchecked Sendable {
        let agent: AgentID
        let session: RPCSession
        let marker: UUID
        let completion: @Sendable (Result<String, Error>) -> Void
        var result: Result<String, Error>?
        var lastAssistant: RPCMessage?
        var expectedModel: String?
        var expectedThinking: String?
        var assistant = OrchestratorAssistant()
        var publishing = false
        var completedProse: String?
        var writes: [String: String] = [:]
        var turnEnded = false
        var settled = false
        var concluding = false
        var terminated = false
        var delivered = false
        var stderrTail: [String] = []
        var receipt: URL?
        var earliestBirth: UInt64?
        var temporary: URL?
        /// This turn's service tier file, written before pi started and removed when the turn is over.
        var usesTierFile = false

        init(agent: AgentID, session: RPCSession, marker: UUID, completion: @escaping @Sendable (Result<String, Error>) -> Void) {
            self.agent = agent
            self.session = session
            self.marker = marker
            self.completion = completion
        }
    }

    let sweeps = DispatchGroup()
    private let queue: DispatchQueue
    private let setup: PiSetup
    private let socket: String
    private let extensionPath: () throws -> String
    private var runs: [AgentID: Run] = [:]
    var observedModel: ((AgentID, String?) -> Void)?
    var activity: ((AgentID, OrchestratorEntry.Kind, String) -> Void)?
    var assistantText: ((AgentID, String, Bool) -> Void)?

    /// Added to every turn's pi environment, for tests to watch the stub; empty in the app.
    var extraEnvironment: [String: String] = [:]
    /// How long pi may take to acknowledge the prompt: its start-up counts.
    var promptTimeout: TimeInterval = 120
    /// How long a turn that has ended, been cancelled or been stopped may take to settle before pi is killed.
    var settleGrace: DispatchTimeInterval = .seconds(5)
    /// After the kill, how long to wait for the exit before abandoning the process (`RPCSession.shutdown`).
    var exitGrace: DispatchTimeInterval = .seconds(10)

    init(queue: DispatchQueue, setup: PiSetup, socket: String,
         extensionPath: @escaping () throws -> String = { try OrchestratorExtension.installedPath() }) {
        self.queue = queue
        self.setup = setup
        self.socket = socket
        self.extensionPath = extensionPath
    }

    /// Starts `prompt` as the agent's next turn and reports its final assistant text, or why there is none.
    /// Throws, with nothing started, when the agent's previous turn has not completed, the session folder
    /// is outside the pi home, the extension is not installed or pi cannot be spawned. Call after
    /// `PiSetup.prepare()` has succeeded. Server queue.
    ///
    /// `images` go with the prompt. `reassert` applies the selected model and level over RPC even on a resumed
    /// session. Verify both before sending: pi can acknowledge a level but silently clamp it to another one.
    /// `serviceTier` applies to a lead only.
    func start(agent: AgentID, session: String, cwd: String, model: String?, thinking: String? = nil, serviceTier: ServiceTier? = nil,
               reassert: Bool = false, images: [NativeImage] = [], lead: Bool, readOnly: Bool = false, prompt: String,
               processMarker: UUID = UUID(), exitReceipt: URL? = nil, directoryFD: Int32? = nil,
               completion: @escaping @Sendable (Result<String, Error>) -> Void) throws {
        guard runs[agent] == nil else { throw OrchestratorTurnFailure.busy }
        // Read-only confinement exists only for engineers; never start one unconfined.
        guard !(readOnly && lead) else { throw OrchestrationError("A lead cannot run a read-only assignment.") }
        let raised = lead && serviceTier.map { $0 != .standard } == true
        var command = try OrchestratorTurn.command(home: setup.files, agent: agent, session: session, cwd: cwd, model: model,
                                                   thinking: thinking, serviceTier: serviceTier,
                                                   lead: lead, socket: socket, extensionPath: try extensionPath())
        command.env.merge(extraEnvironment) { _, value in value }
        if raised, let serviceTier {
            do { try ServiceTierFile.write(serviceTier, for: agent, in: setup.files) }
            catch {
                ServiceTierFile.remove(for: agent, in: setup.files)
                throw OrchestrationError("Fast speed could not be prepared. Nothing was sent.")
            }
        }
        let marker = processMarker.uuidString
        // A standalone test engine has no SDK or shared credentials. For bundled pi only
        // the broker starts a login shell: rc files could repopulate ambient provider keys.
        let bundled = setup.files.engine.packageDirectory != nil
        if bundled { command.argv[1] = "-f" }
        let scopeRequired = !lead || bundled
        let fd = !scopeRequired || directoryFD != nil ? nil : open(cwd, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        defer { if let fd, fd >= 0 { close(fd) } }
        let scope = !scopeRequired ? nil : try OrchestratorWriteScope(home: setup.files, cwd: cwd, session: session,
                                                             directoryFD: directoryFD ?? fd, readOnly: readOnly || lead, lead: lead)
        let launch = scope?.wrap(command) ?? command
        var params = CreateSessionParams(cwd: cwd, command: launch.argv, env: launch.env, runtime: .rpc)
        let earliestBirth = UInt64(Date().timeIntervalSince1970) - 1
        let rpc: RPCSession
        do {
            let auth = try OrchestratorAuth.open(home: setup.files, model: model)
            defer { try? auth?.close() }
            if auth != nil { params.env?["SHEPHERD_ORCHESTRATOR_AUTH"] = "1" }
            rpc = try RPCSession(params: params, queue: queue, workBudget: .shared, processMarker: marker,
                                 directoryFD: directoryFD ?? fd, providerFD: auth?.fileDescriptor)
        } catch {
            if let scope { try? FileManager.default.removeItem(at: scope.temporary) }
            if raised { ServiceTierFile.remove(for: agent, in: setup.files) }
            throw error
        }
        let run = Run(agent: agent, session: rpc, marker: processMarker, completion: completion)
        run.expectedModel = model
        run.usesTierFile = raised
        run.receipt = exitReceipt
        run.temporary = scope?.temporary
        run.earliestBirth = earliestBirth
        runs[agent] = run
        rpc.onEvent = { [weak self, weak run] event in
            guard let self, let run else { return }
            self.handle(event, run)
        }
        rpc.onStderr = { [weak run] line in
            // A provider can include credentials, local paths or a large bundle
            // source line in stderr. Never forward it into the team log.
            guard !bundled, let run else { return }
            run.stderrTail.append(String(line.prefix(500)))
            if run.stderrTail.count > 6 { run.stderrTail.removeFirst() }
        }
        rpc.onExit = { [weak self, weak run] code in
            guard let self, let run else { return }
            self.exited(run, code: code)
        }
        rpc.start()
        var settings: [(RPCCommand, String)] = []
        if reassert {
            if let model, let slash = model.firstIndex(of: "/"), slash > model.startIndex, model.index(after: slash) < model.endIndex {
                settings.append((.setModel(provider: String(model[..<slash]), modelId: String(model[model.index(after: slash)...])), "switch to \(model)"))
            } else if model != nil {
                conclude(run, .failure(OrchestratorTurnFailure.rejected("the model is not provider/id")), turnMayRun: false)
                return
            }
            if let thinking { settings.append((.setThinkingLevel(level: thinking), "set reasoning to \(thinking)")) }
            run.expectedThinking = thinking
            settings.append((.getState, "verify the selected model and reasoning level"))
        }
        send(settings[...], prompt: prompt, images: images, run: run)
    }

    /// The turn's first words to pi, in order: each setting must be taken before the next goes, and the prompt last.
    private func send(_ settings: ArraySlice<(RPCCommand, String)>, prompt: String, images: [NativeImage], run: Run) {
        guard current(run), !run.concluding else { return }
        if let (command, what) = settings.first {
            run.session.request(command, timeout: promptTimeout) { [weak self, weak run] result in
                guard let self, let run else { return }
                switch result {
                case .success(let response) where response.success:
                    if case .getState = command {
                        let actual = response.data?["model"]
                        let model = actual?["provider"]?.stringValue.flatMap { provider in
                            actual?["id"]?.stringValue.map { provider + "/" + $0 }
                        }
                        if let expected = run.expectedModel, model != expected {
                            self.conclude(run, .failure(OrchestratorTurnFailure.rejected("pi did not confirm model \(expected).")), turnMayRun: false)
                            return
                        }
                        if let expected = run.expectedThinking, response.data?["thinkingLevel"]?.stringValue != expected {
                            self.conclude(run, .failure(OrchestratorTurnFailure.rejected("pi did not confirm reasoning level \(expected).")), turnMayRun: false)
                            return
                        }
                    }
                    self.send(settings.dropFirst(), prompt: prompt, images: images, run: run)
                case .success(let response):
                    self.conclude(run, .failure(OrchestratorTurnFailure.rejected("pi could not \(what): \(response.error ?? "no reason given")")), turnMayRun: false)
                case .failure(.timeout):
                    self.conclude(run, .failure(OrchestratorTurnFailure.timeout), turnMayRun: false)
                case .failure(.exited):
                    break // `exited` reports it, with what pi wrote last
                case .failure(let error):
                    self.conclude(run, .failure(OrchestratorTurnFailure.rejected(error.description)), turnMayRun: false)
                }
            }
            return
        }
        let taken: (Result<RPCResponse, RPCError>) -> Void = { [weak self, weak run] result in
            guard let self, let run else { return }
            switch result {
            case .success(let response) where response.success:
                break
            case .success(let response):
                self.conclude(run, .failure(OrchestratorTurnFailure.rejected(response.error ?? "no reason given")), turnMayRun: false)
            case .failure(.timeout):
                self.conclude(run, .failure(OrchestratorTurnFailure.timeout), turnMayRun: true)
            case .failure(.exited):
                break // `exited` reports it, with what pi wrote last
            case .failure(let error):
                self.conclude(run, .failure(OrchestratorTurnFailure.rejected(error.description)), turnMayRun: false)
            }
        }
        if images.isEmpty {
            run.session.request(.prompt(message: prompt), timeout: promptTimeout, completion: taken)
        } else {
            // Encoding the pictures is slow and never runs on this queue; the frame is admitted back on it only
            // if the turn is still the current one and not being stopped.
            run.session.requestPrepared(type: "prompt", timeout: promptTimeout,
                                        preparationBytes: prompt.utf8.count * 12 + images.reduce(0) { $0 + $1.data.count } * 6 + 64 * 1024,
                                        prepare: { .prompt(message: prompt, images: images.map { RPCImage(data: $0.data.base64EncodedString(), mimeType: $0.mimeType) }) },
                                        isCurrent: { [weak self, weak run] in
                                            guard let self, let run else { return false }
                                            return self.current(run) && !run.concluding
                                        },
                                        onAdmitted: {}, onLateResponse: nil, completion: taken)
        }
    }

    /// Ends this agent's running turn, if any, as `.stopped`: pi is told to abort, given `settleGrace` to
    /// settle, then killed. Another agent's turn is untouched. The agent's completion reports the result
    /// (an answer already captured keeps; the process is then killed without waiting). Server queue.
    func stop(_ agent: AgentID) {
        guard let run = runs[agent], !run.delivered else { return }
        if run.concluding {
            terminate(run)
        } else {
            conclude(run, .failure(OrchestratorTurnFailure.stopped), turnMayRun: !run.turnEnded)
        }
    }

    /// The server is dropping its reference. Do not depend on a future timeout (or on
    /// the runner surviving until it fires) to kill or reap an unresponsive turn.
    func shutdown(reapDeadline: DispatchTime) {
        let pending = Array(runs.values).filter { !$0.delivered }
        for run in pending where run.session.isAlive { run.session.signalProcessGroup(SIGKILL) }
        for run in pending {
            run.result = .failure(OrchestratorTurnFailure.stopped)
            run.concluding = true
            run.session.shutdown(reapDeadline: reapDeadline)
            let pid = run.session.processIdentifier
            if pid > 0, kill(pid, 0) == 0 || errno != ESRCH {
                run.result = .failure(OrchestratorTurnFailure.exitUnconfirmed)
            }
            deliver(run)
        }
    }

    /// Whether `pid` is the live pi this runner started for `agent`: the only process the agent's
    /// extension may speak from. True until the process is reaped. Server queue.
    func owns(_ agent: AgentID, pid: pid_t) -> Bool {
        guard let run = runs[agent], run.session.isAlive else { return false }
        return run.session.processIdentifier == pid
    }

    /// The running (or draining) turn's pi, for diagnostics and tests. Server queue.
    func processIdentifier(of agent: AgentID) -> pid_t? {
        runs[agent].map { $0.session.processIdentifier }
    }

    // MARK: Server queue

    private func current(_ run: Run) -> Bool { runs[run.agent] === run && !run.delivered }

    private func handle(_ event: RPCEvent, _ run: Run) {
        guard current(run) else { return }
        switch event {
        case .messageStart(let message):
            if message.role == "assistant", !run.concluding {
                // A following assistant proves the preceding prose was intermediate, not
                // the answer that `finish` commits. Never append the final reply twice.
                if let previous = run.completedProse { assistantText?(run.agent, previous, true) }
                run.completedProse = nil
                run.lastAssistant = nil
                assistantText?(run.agent, "", false)
            }
            run.assistant.start(message)
        case .messageUpdate(let delta):
            guard !run.concluding, run.assistant.update(delta), !run.publishing else { break }
            run.publishing = true
            queue.asyncAfter(deadline: .now() + .milliseconds(65)) { [weak self, weak run] in
                guard let self, let run, self.current(run), !run.concluding, run.publishing else { return }
                run.publishing = false
                self.assistantText?(run.agent, run.assistant.text, false)
            }
        case .messageEnd(let message) where message.role == "assistant":
            run.publishing = false
            run.lastAssistant = message
            if !run.concluding, case .success(let text) = OrchestratorTurn.answer(messages: [message], fallback: nil) {
                run.completedProse = text.isEmpty ? nil : text
                assistantText?(run.agent, text, false)
            } else {
                run.completedProse = nil
                assistantText?(run.agent, "", false)
            }
            let actual = message.provider.flatMap { provider in message.model.map { provider + "/" + $0 } }
            observedModel?(run.agent, actual)
            if let usage = message.usage {
                var fields = [actual ?? "Unreported model"]
                if let prompt = usage.prompt { fields.append("\(prompt) input") }
                if let output = usage.output, output >= 0, output < Double(Int.max) { fields.append("\(Int(output)) output") }
                if fields.count > 1 { activity?(run.agent, .usage, fields.joined(separator: " · ")) }
            }
        case .toolExecutionStart(let id, let name, let args, _) where name == "edit" || name == "write":
            if case .object(let fields) = args, case .string(let path) = fields["path"], !path.isEmpty {
                run.writes[id] = String(path.prefix(512))
            }
        case .toolExecutionEnd(let id, _, _, let failed, _):
            if let path = run.writes.removeValue(forKey: id), !failed { activity?(run.agent, .file, path) }
        case .agentEnd(let messages, let willRetry):
            guard !willRetry else { return }
            run.turnEnded = true
            let answer = OrchestratorTurn.answer(messages: messages, fallback: run.lastAssistant)
            conclude(run, answer.mapError { $0 as Error }, turnMayRun: false)
        case .agentSettled:
            run.settled = true
            if run.concluding { terminate(run) }
        case .extensionUIRequest(let request) where OrchestratorTurn.isDialog(request):
            // Fail closed: a decision (a permission, a choice) belongs to a person, and a background turn has none.
            run.session.send(.extensionUIResponse(id: request.id, cancelled: true))
            conclude(run, .failure(OrchestratorTurnFailure.consentRequested(request.title ?? request.method)), turnMayRun: !run.turnEnded)
        default:
            break
        }
    }

    /// Records `result` (the first one decided stays), then lets pi finish: `turnMayRun` aborts a turn
    /// in flight and waits for it to settle (at most `settleGrace`); otherwise it is done and pi is
    /// stopped once it has settled.
    private func conclude(_ run: Run, _ result: Result<String, Error>, turnMayRun: Bool) {
        guard current(run) else { return }
        if run.result == nil { run.result = result }
        guard !run.concluding else { return }
        run.concluding = true
        if turnMayRun { run.session.send(.abort) }
        if run.settled || (!turnMayRun && !run.turnEnded) {
            // Settled, or never took a turn: nothing left to wait for.
            terminate(run)
        } else {
            queue.asyncAfter(deadline: .now() + settleGrace) { [weak self, weak run] in
                guard let self, let run, self.current(run) else { return }
                self.terminate(run)
            }
        }
    }

    /// SIGTERM to pi's process group (SIGKILL after `RPCSession.killGrace`); a process that outlives that
    /// is abandoned after `exitGrace` and reported anyway.
    private func terminate(_ run: Run) {
        guard current(run), !run.terminated else { return }
        run.terminated = true
        run.session.kill()
        let deadline = DispatchTime.now() + RPCSession.killGrace + exitGrace
        queue.asyncAfter(deadline: deadline) { [weak self, weak run] in
            guard let self, let run, self.current(run) else { return }
            ShepherdLog.warning("orchestrator turn for \(run.agent.rawValue): pi did not exit after being killed; abandoning it")
            run.result = .failure(OrchestratorTurnFailure.exitUnconfirmed)
            run.session.shutdown()
            self.deliver(run)
        }
    }

    private func exited(_ run: Run, code: Int32?) {
        guard current(run) else { return }
        if run.result == nil {
            let detail: String
            if setup.files.engine.packageDirectory != nil {
                let model = run.expectedModel ?? "the selected model"
                detail = "Check that \(model) is available, its provider extension loads, and you're signed in on the host. Then retry."
            } else {
                detail = run.stderrTail.joined(separator: "\n")
            }
            run.result = .failure(OrchestratorTurnFailure.exited(code: code, detail: detail))
        }
        deliver(run)
    }

    private func deliver(_ run: Run) {
        guard current(run) else { return }
        run.delivered = true
        run.session.onEvent = nil
        // A child can leave pi's process group. Keep the writer reservation until an
        // off-queue sweep of this activation's marker has also confirmed its exit.
        let sweep = ThreadProcessSweep(markers: [run.marker.uuidString], earliestBirth: run.earliestBirth)
        let needsProof = run.receipt != nil
        // Host shutdown may drop the delivery callback. Publish exit proof before
        // the shutdown barrier, but never for an abandoned child.
        let receipt: URL?
        if case .failure(let error) = run.result, error as? OrchestratorTurnFailure == .exitUnconfirmed {
            receipt = nil
        } else { receipt = run.receipt }
        sweeps.enter()
        Task.detached { [self] in
            let report = await sweep.run()
            let confirmed = report.confirmedEmpty || (report.complete && (!needsProof || sweep.confirmsExit()))
            if !confirmed { ShepherdLog.warning("Orchestrator: \(report.summary)") }
            if confirmed, let temporary = run.temporary { try? FileManager.default.removeItem(at: temporary) }
            // The speed file belongs to this one turn. Gone, a straggling pi reads Standard.
            if run.usesTierFile { ServiceTierFile.remove(for: run.agent, in: setup.files) }
            if confirmed, let receipt {
                do { try OrchestratorOwner.exitProof(run.marker).write(to: receipt, options: .atomic) }
                catch { ShepherdLog.warning("Could not record a writer exit for recovery.") }
            }
            sweeps.leave()
            // Shutdown waits for the sweep, never for this queue or delivery callback.
            queue.async { [self] in
                runs[run.agent] = nil
                guard confirmed else {
                    run.completion(.failure(OrchestratorTurnFailure.exitUnconfirmed))
                    return
                }
                run.completion(run.result ?? .failure(OrchestratorTurnFailure.exited(code: nil, detail: "")))
            }
        }
    }
}
