import Darwin
import Foundation
import ShepherdCore
import ShepherdProtocol

/// The child runtime the host runs for a parent whose harness has none of its own (Kestrel): the same helpers, tools,
/// notices, questions, limits, records and controls as pi's (`Extensions/shepherd-children.ts`, which is the spec), owned
/// by the host so any harness can be a parent and a helper can run on any harness its model names.
///
/// State is guarded by one lock; nothing waits while holding it. A tool call waits on its own thread (`ShepherdHostTools`),
/// a helper's frames arrive on its reader thread, and the one-second tick runs on a private queue.
final class HostChildren: @unchecked Sendable {
    struct Configuration {
        var agentID: AgentID
        /// The parent's harness: what `model: inherit` runs a helper on.
        var parentEngine: AgentEngine
        /// The parent's conversation id: what its records and restores belong to.
        var owner: String
        var cwd: String
        /// `<socket folder>/children`, as the pi runtime keeps its helpers.
        var root: URL
        var subagents: URL
        var defaults: ChildProfiles.Defaults
        var userHome: String = NSHomeDirectory()
        /// The folders of skills a profile names a skill from: the space's, then Settings ▸ Skills'.
        var skillDirectories: [URL] = []
        /// What the parent can call, by the names helpers' tools have (`ChildProfiles.parentAllows`).
        var parentTools: [String] = ChildProfiles.piBuiltinTools
        /// Settings ▸ Agents ▸ Show subagent runs: whether the rows reach the thread.
        var display = true
        var launcher: ChildLauncher
        /// Tests shorten it, as they do a thread's stall bound.
        var stallBound: TimeInterval = HostChildren.stallBound
        /// How long a helper's process has to open its session (`get_state`) before the host stops it. It bounds the start,
        /// never a turn: no model request exists yet.
        var startBound: TimeInterval = 20
        /// How long a helper has to acknowledge its prompt. Past it the host looks at what the helper did, not at the clock.
        var promptBound: TimeInterval = 10
        /// How long a start waits for the launch inventory. Past it the model reads as unverified and the start is refused.
        var resolveBound: TimeInterval = 40
        /// What a helper's silence is measured on, in milliseconds: time awake, so a sleeping Mac is not a silent model.
        var awakeClock: () -> Double = HostChildren.awake
        /// `SHEPHERD_OWNED_THREAD` of the parent, for its helpers' process ownership.
        var ownedThread: String?
        /// What runs a workflow's script (`WorkflowWorker`): this host's Kestrel command with the worker's argument.
        var workflowWorker: [String] = KestrelEngine.app.command + [WorkflowWorker.argument]
        /// A Project worker's helpers are authorized per activation (`authorizeScope`); a coordinator has none.
        var projectWorker = false
        var projectCoordinator = false
    }

    /// What the runtime asks of the host.
    struct Host {
        /// The parent's model, qualified by harness (`kestrel:provider/id`), and thinking level.
        var parentModel: () -> (model: String?, thinking: String?)
        /// Possibly stale picker rows, for diagnostics only after live Pi discovery refuses a model.
        var piModels: () -> [String]
        /// The parent's conversation as wire messages, for a fork.
        var parentMessages: () -> [[String: Any]]
        /// The parent's current rows (full replacement), published like pi's `setAgentChildren`.
        var publish: ([ChildRun]) -> Void
        /// The Project activation a helper started in the parent's turn (its user message's time) belongs to, or why none
        /// may start (`SessionServer`'s `childScope`).
        var authorizeScope: (_ userTimestamp: Double?) throws -> ProjectChildScope? = { _ in nil }
        /// Stops what a helper attempt left running in the background (`SHEPHERD_OWNED_BASH`).
        var sweep: (_ attempt: String) -> Void = { _ in }
        /// Only a definite rejection is safe to retry. An RPC timeout can follow a successful wake.
        var deliver: (_ content: String, _ triggerTurn: Bool, _ completion: @escaping (Delivery) -> Void) -> Void
        /// The parent design agent's relayed design tools (`HostChildren+DesignRelay`); nil for a parent that draws no design.
        var designRelay: () -> DesignRelay? = { nil }
        /// Per launch, including resumes. Blocking on the calling tool's thread only.
        var authorizeFast: (_ model: String, _ cwd: String, _ prompt: String, _ cancellation: ToolCallCancellation?) throws -> Void = { _, _, _, _ in
            throw Failure("Fast helper authorization unavailable. Do not retry.")
        }
        /// Kestrel's model listing for relayed pictures.
        var kestrelModels: () -> ModelListing = { ModelListing(models: [], defaultModel: nil) }
        /// Whether `engine`, enabled, installed and signed in as it is now, offers a model someone named, and the levels it
        /// reports for it (`SessionServer.resolveLaunch`). Only helper harnesses are asked (`helperEngines`), each by name.
        /// Unanswered reads as unverified, which refuses the start: there is no harness to fall back to.
        var resolveLaunch: @Sendable (_ model: String, _ engine: AgentEngine) async
            -> Result<LaunchInventory.Resolution, LaunchInventory.Problem> = { _, _ in .failure(.checking) }
    }

    /// A command keeps its waiter after `finish()` removes it from the run table, so
    /// exit diagnosis and waiter cleanup can commit together before any exit notice.
    final class CommandWaiter: @unchecked Sendable {
        let gate: ChildGate
        var result: Result<[String: Any]?, Failure>?

        init(_ gate: ChildGate) { self.gate = gate }
    }

    /// One question to the launch inventory, shared by the starts that ask it at once (a workflow's helpers on one model).
    final class LaunchAnswer: @unchecked Sendable {
        let gate = ChildGate()
        /// Protected by the runtime lock. Only the last departing waiter retires the task.
        var waiters: Set<UUID> = []
        var task: Task<Void, Never>?
        var result: Result<LaunchInventory.Resolution, LaunchInventory.Problem>?
    }

    static let keptRuns = 64
    static let maxText = 16 * 1024
    static let stallBound: TimeInterval = 600
    static let answerWait: TimeInterval = 20

    let configuration: Configuration
    let host: Host
    let lock = NSRecursiveLock()
    var runs: [String: Run] = [:]
    var order: [String] = []
    var workflows: [String: Workflow] = [:]
    var workflowOrder: [String] = []
    var dropped: [String: String] = [:]
    var droppedOrder: [String] = []
    // A replacement runtime reads after all checkpoints enqueued by its predecessor.
    static let noticeIO = DispatchQueue(label: "shepherd.child-notices", qos: .utility)
    var pending: [String: Notice] = [:]
    var pendingOrder: [String] = []
    var active = true
    var parentWorking = false
    var parentCompacting = false
    var parentInterrupted = false
    var parentInputVersion = 0
    var userInputWaiting = false
    var lastParentStop: String?
    let ticks = DispatchQueue(label: "shepherd.children.tick")
    var timer: DispatchSourceTimer?
    var refresh: DispatchSourceTimer?
    var publishPending = false
    var lastRows: Data?
    var watchers: [String: DispatchSourceFileSystemObject] = [:]
    let admission = ChildWaiters()
    let project = ProjectState()
    final class QueueStart {
        let done = ChildGate()
        var failure: Error?
    }
    var queueStarts: [String: QueueStart] = [:]
    /// The lookups a new start may join, and how many starts wait on any lookup (`askInventory`).
    var resolving: [String: LaunchAnswer] = [:]
    var lookupWaiters = 0
    /// A command the helper never answered in time, and one it left unanswered by exiting (`Failure.code`).
    static let unanswered = "unanswered", exitedUnanswered = "exited_unanswered"

    enum Delivery { case accepted, rejected, unknown }
    var sending = false
    var retryDelay: TimeInterval = 0.1
    var parentGeneration = 0
    struct Notice: Codable {
        let id: String
        let token: UUID
        let attempt: String?
        let queuedAt: Double
        var content: String
        var wake: Bool
        var question: Bool
        var uncertain = false
    }

    init(configuration: Configuration, host: Host) {
        self.configuration = configuration
        self.host = host
    }

    // MARK: - Texts (shepherd-children.ts)

    static let askRule = "You never talk to the user: nothing you write reaches them. When you are blocked on a question, or on a decision that is not yours to make, ask your parent, never the user: call shepherd_parent_message with needsReply: true and your question (options: when it has a few possible answers), then finish your turn. Your parent answers it, or asks the user and passes the answer down, and your work continues with the answer. A question inside your final answer is read as a result, not as a question. Don't guess when the answer matters, and don't ask what you can find out yourself."
    static let paceRule = "Work in few round trips: put independent reads, searches and commands in one message so they run together, and don't read a file again unless it changed."
    static let waitRule = "Your parent's messages reach you only between tool calls, so keep each call short: never wait with sleep. Run a long job in the background with its output in a file, then call wait."
    static let askedJobsNote = "Background jobs you started before asking were stopped when that turn ended; start again any you still need."
    static let uiRefusal = "A child never reaches the user: ask your parent with shepherd_parent_message (needsReply: true) and finish your turn."
    static let parentQuestionGuide = "Each child above that needs a reply asked you, its parent, a question it cannot settle itself. It never reaches the user, so it is waiting on you.\n"
        + "- Answer it yourself if you can, from what you know, the files or your tools: call shepherd_child_resume with the child's id, your answer as message and its questionID (shepherd_child_message takes the same arguments).\n"
        + "- Only if you cannot, ask the USER yourself, in your own reply: your question tool if you have one, otherwise a plain question in your message. Then end your turn; the question stays pending. When the user answers, pass the answer down the same way, with the same id and questionID.\n"
        + "- Do not ignore a question, and do not ask the user what you can answer. With several questions, answer what you can and put the rest in one message to the user, naming each child."

    static func clip(_ text: String?, _ limit: Int = maxText) -> String {
        RPCThreadState.clippedText(text ?? "", limit: limit)
    }

    /// A cut that says so and where the rest is. The marker fits inside the limit, so a later clip keeps it.
    static func clipMarked(_ text: String, rest: String) -> String {
        guard text.utf8.count > maxText else { return text }
        let mark = "\n[Cut at \(maxText / 1024) KiB. \(rest)]"
        return clip(text, maxText - mark.utf8.count) + mark
    }

    static func clipAnswer(_ text: String, _ run: Run) -> String {
        clipMarked(text, rest: "The full conversation is in \(run.sessionFile)")
    }

    static func shortReason(_ value: Any?) -> String? {
        guard let text = value as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return clip(text.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: \.isWhitespace).joined(separator: " "), 120)
    }

    static func title(_ run: Run) -> String { run.name.map { "\($0) · \(run.role)" } ?? run.role }

    static func askLine(_ run: Run) -> String {
        let options = run.questionOptions.flatMap { $0.isEmpty ? nil : "\nOptions it offered: \($0.joined(separator: " | "))" } ?? ""
        return "Child \(run.id) (\(title(run))): Needs reply: \(run.questionText ?? clip(run.output, 600))\(options)\nAttempt: \(run.attempt ?? "unknown")\nquestionID: \(run.questionID ?? "")"
    }

    static func parentAction(_ run: Run) -> String {
        "This child asked its parent (you) a question and waits on you; it never reaches the user. Answer it yourself if you can: shepherd_child_resume {id: \"\(run.id)\", message: <your answer>, questionID: \"\(run.questionID ?? "")\"}. If you cannot, ask the USER yourself in your reply, end your turn, and pass their answer down with the same call. Do not ask the user what you can answer."
    }

    /// First two sentences of a result, at most 240 characters, for its row.
    static func summarize(_ text: String?, limit: Int = 240) -> String? {
        let flat = (text ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !flat.isEmpty else { return nil }
        let sentences = flat.matches(of: #/.+?[.!?]+(?=\s|$)|.+$/#).map { String($0.output).trimmingCharacters(in: .whitespaces) }
        let out = (sentences.isEmpty ? [flat] : Array(sentences.prefix(2))).joined(separator: " ")
        return out.count > limit ? String(out.prefix(limit - 1)).trimmingCharacters(in: .whitespaces) + "…" : out
    }

    /// The obvious action field first, then the first result line, as the thread's tool rows preview a call.
    static func toolPreview(_ args: [String: Any]?, _ result: String? = nil) -> String? {
        func first(_ value: Any?) -> String? {
            guard let text = value as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return String((text.split(separator: "\n", omittingEmptySubsequences: false).first ?? "").prefix(120))
        }
        return first(args?["path"]) ?? first(args?["command"]) ?? first(args?["pattern"]) ?? first(args?["url"]) ?? first(args?["query"])
            ?? first((result ?? "").split(separator: "\n").first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.map(String.init))
    }

    /// Lines an edit added and removed, as a multiset difference so moved lines cancel; pi's `oldText`/`newText` and
    /// Kestrel's `old_string`/`new_string` alike.
    static func editDiff(_ args: [String: Any]?) -> (added: Int, removed: Int)? {
        func pair(_ object: [String: Any]) -> (String, String)? {
            if let old = object["oldText"] as? String, let new = object["newText"] as? String { return (old, new) }
            if let old = object["old_string"] as? String, let new = object["new_string"] as? String { return (old, new) }
            return nil
        }
        let edits: [[String: Any]] = (args?["edits"] as? [[String: Any]]) ?? (args.flatMap { pair($0) != nil ? [$0] : nil } ?? [])
        guard !edits.isEmpty else { return nil }
        var added = 0, removed = 0
        for edit in edits {
            guard let (old, new) = pair(edit) else { continue }
            var counts: [Substring: Int] = [:]
            for line in old.isEmpty ? [] : old.split(separator: "\n", omittingEmptySubsequences: false) { counts[line, default: 0] += 1 }
            for line in new.isEmpty ? [] : new.split(separator: "\n", omittingEmptySubsequences: false) { counts[line, default: 0] -= 1 }
            for value in counts.values { if value > 0 { removed += value } else { added -= value } }
        }
        return (added, removed)
    }

    static func now() -> Double { (Date().timeIntervalSince1970 * 1000).rounded(.down) }

    /// Milliseconds awake since boot: `DispatchTime` stops while the Mac sleeps.
    static func awake() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }

    static func json(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject([value]),
              let data = try? JSONSerialization.data(withJSONObject: [value], options: [.withoutEscapingSlashes]) else { return "null" }
        return String(String(decoding: data, as: UTF8.self).dropFirst().dropLast())
    }

    struct Failure: Error, CustomStringConvertible {
        var description: String
        var code: String?
        init(_ description: String, code: String? = nil) { self.description = description; self.code = code }
    }
}

/// A one-shot event many can wait on (a helper's process closing, a start finishing).
final class ChildGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var opened = false

    var isOpen: Bool { condition.withLock { opened } }

    func open() {
        condition.withLock {
            guard !opened else { return }
            opened = true
            condition.broadcast()
        }
    }

    /// True when it opened within `timeout` (forever when nil).
    @discardableResult
    func wait(timeout: TimeInterval? = nil, cancellation: ToolCallCancellation? = nil) -> Bool {
        let token = cancellation?.onCancel { [weak self] in self?.condition.withLock { self?.condition.broadcast() } }
        defer { if let token { cancellation?.remove(token) } }
        let deadline = timeout.map { Date().addingTimeInterval($0) }
        return condition.withLock {
            while !opened {
                if cancellation?.isCancelled == true { return false }
                if let deadline {
                    if !condition.wait(until: deadline) { return opened }
                } else { condition.wait() }
            }
            return true
        }
    }
}

/// Wakes every waiter at each notify; a waiter checks again after each wake (the pi runtime's `lifecycleWaiters`).
final class ChildWaiters: @unchecked Sendable {
    private let condition = NSCondition()
    private var version = 0

    func notify() { condition.withLock { version += 1; condition.broadcast() } }

    /// Waits for the next notify, at most `timeout`; false when cancelled.
    func wait(timeout: TimeInterval = 1, cancellation: ToolCallCancellation?) -> Bool {
        condition.withLock {
            let start = version
            let deadline = Date().addingTimeInterval(timeout)
            while version == start, cancellation?.isCancelled != true {
                if !condition.wait(until: deadline) { break }
            }
            return cancellation?.isCancelled != true
        }
    }
}

extension HostChildren {
    /// One helper: its record, and its process while it runs.
    final class Run {
        enum Uncertainty: String { case launch, resumeAnswer }
        enum LaunchSteerOutcome: Equatable { case pending, accepted, rejected }

        let id: String
        let dir: URL
        var owner: String
        var role: String
        var name: String?
        /// As the thread shows it: `provider/id` for pi, `kestrel:provider/id` for Kestrel.
        var model: String
        var engine: AgentEngine
        var cwd: String
        var thinking: String?
        var requestedThinking: String?
        var speed: ServiceTier?
        var task: String
        var context: String
        var delivery: String
        var profileSource: String?
        var systemPromptMode: String?
        var inheritProjectContext: Bool?
        var skills: [String] = []
        var extensions: [String] = []
        var workflowID: String?
        var tools: [String]
        var state = "queued"
        var startedAt = HostChildren.now()
        var endedAt: Double?
        var sessionFile: String
        var output = ""
        var error: String?
        var queueRequestID: String?
        var toolCallID: String?
        var stepIndex: Int?
        var turns = 0, toolCalls = 0, tokens = 0, added = 0, removed = 0
        var files: [(path: String, added: Int, removed: Int)] = []
        var currentTool: String?
        var latestTool: String?
        var lastActivity: [String: Any]?
        var contextPercent: Double?
        var needsReply = false
        var questionID: String?
        var questionText: String?
        var questionShort: String?
        var questionOptions: [String]?
        var questionNotified = false
        /// A queued steer is not proof that the harness consumed this answer.
        var pendingAnswer: (question: String, message: String)?
        var resumePrompt: (command: String, question: String)?
        /// A negative answer acknowledgement waits for correlated turn evidence; no evidence preserves the refusal.
        var resumeRejection: (command: String, question: String, failure: Failure)?
        var uncertainty: Uncertainty?
        var promptMayHaveBeenConsumed = false
        var attempt: String?
        var exitCode: Int32?
        var lastStop: String?
        var omittedInFlight: Int?
        var paused = false
        var settled = false
        var exited = true
        var cancelled = false
        /// The host stopped it itself (silence, a limit, or a start that never opened), so it reads failed, not stopped.
        var stalled = false
        var preparing = false
        /// Only while launch waits for the initial prompt (handoff is blocked). Never a steer.
        var launchPromptID: String?
        /// That prompt's negative acknowledgement, held without waking its waiter: a later acceptance or turn
        /// settles instead, and the wait's end delivers this. Single flight, as `launchPromptID`. Never a steer.
        var launchRejection: Failure?
        /// Steer acknowledgements remain attributable until the opening prompt settles. Untagged turn evidence can
        /// only override a held launch rejection when every steer pending at that evidence was rejected.
        var launchSteerOutcomes: [String: LaunchSteerOutcome] = [:]
        var launchUntaggedEvidenceCandidates: [Set<String>] = []
        /// On `Configuration.awakeClock`, not wall time.
        var lastOutputAt = HostChildren.awake()
        var launchCounts = (toolCalls: 0, turns: 0)
        /// This launch's tokens without cached reads, which `tokens` counts again on every request.
        var launchTokens = 0
        var controlNotice: String?
        var controlRequestID: String?
        var controlBusy = false
        var controlsPending = false
        var process: ChildProcess?
        var token: String?
        var waiting: [String: CommandWaiter] = [:]
        var runningTools: [(id: String, name: String, args: [String: Any], activity: [String: Any])] = []
        var availableTools: [String]?
        var stopping: ChildGate?
        var closed = ChildGate()
        var starting: ChildGate?
        var sessionID: String?
        var drainTimer: DispatchWorkItem?
        var projectScope: ProjectChildScope?
        /// The design tools its profile listed that its design agent runs for it, and those calls in flight (`HostChildren+DesignRelay`).
        var relayTools: [String] = []
        var relays: [String: ToolCallCancellation] = [:]

        init(id: String, dir: URL, owner: String, role: String, name: String?, model: String, engine: AgentEngine, cwd: String,
             thinking: String?, task: String, context: String, delivery: String, tools: [String], sessionFile: String) {
            self.id = id; self.dir = dir; self.owner = owner; self.role = role; self.name = name; self.model = model
            self.engine = engine; self.cwd = cwd; self.thinking = thinking; self.task = task; self.context = context
            self.delivery = delivery; self.tools = tools; self.sessionFile = sessionFile
            closed.open()
        }

        var live: Bool { state == "running" || state == "queued" }
    }

    /// A scripted workflow of helpers (`shepherd_workflow`).
    final class Workflow {
        let id: String
        var owner: String
        var state = "running"
        var async: Bool
        var keys: [(key: String, run: Run)] = []
        var claims: Set<String> = []
        var starts = 0
        var explicitCancel = false
        var output: Any?
        var error: String?
        var cleaned = false
        let cancellation = ToolCallCancellation()
        let done = ChildGate()
        var delivery: String?
        var projectScope: ProjectChildScope?

        init(id: String, owner: String, async: Bool) { self.id = id; self.owner = owner; self.async = async }
    }
}
