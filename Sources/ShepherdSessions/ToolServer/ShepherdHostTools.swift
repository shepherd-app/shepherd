import Foundation
import ShepherdProtocol

/// Shepherd's tools for one Kestrel thread, served by the host over the thread's own RPC channel: it registers them with
/// Kestrel (`register_tools`) and answers each `tool_request` itself, as `ShepherdToolServer` answers a harness that only
/// takes MCP. Kestrel is Shepherd's own harness, so it gets every tool this way and no tool server process.
///
/// A call runs on a thread of its own, never on the server's queues: a tool may wait minutes on a person or another
/// thread. It asks the host as the thread's agent, over connections the server binds to this thread
/// (`SessionServer.hostToolsConnection`), with the thread's own computer use driver. A `tool_cancel` (the run stopped, or
/// Kestrel gave up waiting) ends what the call waits on and drops its answer; `end()` does that for every call when the
/// thread's process ends, and closes the connections and the driver.
final class ShepherdHostTools: @unchecked Sendable {
    private let host: HostSocket
    private let send: @Sendable (RPCCommand) -> Void
    private let lock = NSLock()
    private var tools: [String: ShepherdTool] = [:]
    private var calls: [String: ToolCallCancellation] = [:]
    /// What each call in flight asked, for the build an update hands this thread to.
    private var asked: [String: Handoff] = [:]
    private var ended = false

    /// `connect` makes one bound connection to the host; `send` writes a command to the thread's process, from any thread.
    init(agentID: String, connect: @escaping @Sendable () throws -> Int32, send: @escaping @Sendable (RPCCommand) -> Void) {
        host = HostSocket(agentID: agentID, computerUse: ComputerUse.Session(), connect: connect)
        self.send = send
        // Another thread's report is context the thread reads without a turn, labelled as pi's panes extension labels it,
        // so the host sees it land (`shepherd-peer-report` with its delivery's id) and the thread keeps it hidden.
        host.onReport = { text, id in
            send(.customMessage(content: text, customType: "shepherd-peer-report",
                                details: id > 0 ? .object(["shepherdPeerDeliveryID": .number(Double(id))]) : nil, deliverAs: .context))
        }
    }

    /// What the tools read as the thread's environment: its launch's, which alone says which tools it gets and how they run.
    /// The host adds only what any process it starts (the computer use driver) needs to run, never a setting: whatever
    /// else the host's own environment holds (a host started from another agent's shell holds that agent's `SHEPHERD_*`)
    /// is not the thread's.
    static func environment(launch: [String: String], folder: String? = nil,
                            host: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var environment = host.filter { processBasics.contains($0.key) }.merging(launch) { $1 }
        environment[ShepherdTools.folderKey] = folder
        return environment
    }

    /// What a process needs from its parent to run as the person: who and where they are, and their locale.
    static let processBasics: Set<String> = ["HOME", "USER", "LOGNAME", "SHELL", "PATH", "LANG", "LC_ALL", "LC_CTYPE",
                                             "TMPDIR", "TZ", "NODE_EXTRA_CA_CERTS", "SSL_CERT_FILE"]

    /// The thread's tools for its launch environment, as the registration that offers them. Blocking (computer use may
    /// start its driver to read its list): never on the server's queues. `tools` replaces the list, for tests.
    func registration(environment: [String: String], tools offered: [ShepherdTool]? = nil) -> RPCCommand {
        // The child runtime's tools come from the host that runs it (`HostChildren`), for a thread that has native subagents on.
        let list = offered ?? (ShepherdTools.available(environment: environment) + HostChildren.tools(environment: environment))
        lock.withLock { tools = Dictionary(list.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first }) }
        // The thread's agent channel is open from its start, as a pi's panes extension's is: another thread's message for
        // it arrives there.
        if offered == nil { host.open() }
        return .registerTools(list.map(Self.definition))
    }

    /// A tool as Kestrel is offered it: its parameters' schema as JSON, an empty object schema when they don't read.
    static func definition(_ tool: ShepherdTool) -> RPCHostTool {
        let schema = (try? JSONDecoder().decode(JSONValue.self, from: Data(tool.parameters.utf8))).flatMap { value -> JSONValue? in
            if case .object = value { return value }
            return nil
        } ?? .object(["type": .string("object"), "properties": .object([:])])
        return RPCHostTool(name: tool.name, description: tool.description, parameters: schema)
    }

    /// A call in flight, as an update hands it to the next build.
    struct Handoff: Codable { var id: String; var name: String; var arguments: JSONValue?; var toolCallID: String? }

    /// Tools that only wait for something to become true: the next build asks again and the agent gets the one answer. Any other
    /// tool may already have done its work, so an update lets it answer first rather than run it twice.
    static let repeatable: Set<String> = ["agent_wait", "fleet_wait"]

    /// The calls in flight, nil while one must finish here. Its answer goes out
    /// through the session's queue, which the hand-over holds.
    func handoff() -> [Handoff]? {
        lock.withLock {
            guard asked.values.allSatisfy({ Self.repeatable.contains($0.name) }) else { return nil }
            return Array(asked.values)
        }
    }

    /// Asks again what a previous build was waiting on, once `registration` has filled the tools.
    func adopt(_ calls: [Handoff]) {
        for call in calls { self.call(id: call.id, name: call.name, arguments: call.arguments, toolCallID: call.toolCallID) }
    }

    /// Runs one call and answers it, unless it is cancelled first. Any thread; returns at once.
    func call(id: String, name: String, arguments: JSONValue?, toolCallID: String? = nil) {
        let cancellation = ToolCallCancellation()
        cancellation.toolCallID = toolCallID
        let tool: ShepherdTool? = lock.withLock {
            guard !ended, !id.isEmpty, calls[id] == nil else { return nil }
            calls[id] = cancellation
            asked[id] = Handoff(id: id, name: name, arguments: arguments, toolCallID: toolCallID)
            return tools[name]
        }
        guard lock.withLock({ calls[id] === cancellation }) else { return }
        guard let tool else {
            finish(id, cancellation, content: [.text("Unknown tool: \(name)")], isError: true)
            return
        }
        let host = self.host
        let thread = Thread { [weak self] in
            let content: [ToolContent], isError: Bool
            do {
                content = try cancellation.run { try tool.call(Self.arguments(arguments), host) }
                isError = false
            } catch {
                (content, isError) = ([.text("\(error)")], true)
            }
            self?.finish(id, cancellation, content: content, isError: isError)
        }
        thread.name = "shepherd.host-tool"
        thread.start()
    }

    /// A design agent's tools its helpers may use through it (`ChildProfiles.designRelayedTools`), as it is offered them, and how
    /// one runs as this thread's agent on its connections, on the calling thread (`HostChildren+DesignRelay`). Nil once the
    /// thread's process ended, or for a thread that draws no design.
    func designRelay() -> HostChildren.DesignRelay? {
        let relayed: [String: ShepherdTool] = lock.withLock {
            guard !ended else { return [:] }
            return tools.filter { ChildProfiles.designRelayedTools.contains($0.key) }
        }
        guard !relayed.isEmpty else { return nil }
        let host = self.host
        return HostChildren.DesignRelay(tools: relayed) { tool, arguments in try tool.call(arguments, host) }
    }

    /// Kestrel no longer waits for `id`: what it waits on ends, and its answer is dropped.
    func cancel(id: String) {
        lock.withLock { asked[id] = nil; return calls.removeValue(forKey: id) }?.cancel()
    }

    /// The thread's process ended: every call is cancelled, and the host's connections and the computer use driver close.
    func end() {
        let running: [ToolCallCancellation] = lock.withLock {
            ended = true
            defer { calls.removeAll() }
            return Array(calls.values)
        }
        for call in running { call.cancel() }
        // Off the caller's queue: the driver's lock can be held while it starts.
        let host = self.host
        DispatchQueue.global(qos: .utility).async {
            host.close()
            host.computerUse.shutdown()
        }
    }

    private func finish(_ id: String, _ cancellation: ToolCallCancellation, content: [ToolContent], isError: Bool) {
        // Only a call still waited for is answered.
        guard lock.withLock({ () -> Bool in
            guard calls[id] === cancellation, !cancellation.isCancelled else { return false }
            calls[id] = nil
            asked[id] = nil
            return true
        }) else { return }
        send(.toolResponse(id: id, content: content.map(Self.block), isError: isError))
    }

    static func block(_ content: ToolContent) -> RPCToolResponseBlock {
        switch content {
        case .text(let text): .text(text)
        case .image(let data, let mimeType): .image(data: data, mimeType: mimeType)
        }
    }

    /// The arguments as the tools read them: what JSON reads as, as the tool server parses a call's.
    static func arguments(_ value: JSONValue?) -> [String: Any] {
        guard let value, let data = try? JSONEncoder().encode(value) else { return [:] }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }
}

/// A host tool call that can be stopped before it answers. What the call waits on (`HostSocket.request`, the computer
/// use driver) watches the call it runs for, found through its thread, and stops waiting when it is cancelled.
final class ToolCallCancellation: @unchecked Sendable {
    private static let key = "shepherd.tool-call"
    private let lock = NSLock()
    private var cancelled = false
    private var nextWatch = 0
    private var watches: [Int: () -> Void] = [:]
    /// The model's tool call this answers, when the harness named it.
    var toolCallID: String?

    /// The call this thread runs, if any.
    static var current: ToolCallCancellation? { Thread.current.threadDictionary[key] as? ToolCallCancellation }

    var isCancelled: Bool { lock.withLock { cancelled } }

    /// Runs `body` as this call, on the calling thread.
    func run<T>(_ body: () throws -> T) rethrows -> T {
        Thread.current.threadDictionary[Self.key] = self
        defer { Thread.current.threadDictionary.removeObject(forKey: Self.key) }
        return try body()
    }

    /// What a stopped call's tool reads.
    func check() throws {
        if isCancelled { throw ToolFailure("The run was stopped.", code: "cancelled") }
    }

    /// Calls `handler` once when the call is cancelled (at once if it already is). The token removes it.
    func onCancel(_ handler: @escaping () -> Void) -> Int {
        let (token, now): (Int, Bool) = lock.withLock {
            nextWatch += 1
            if !cancelled { watches[nextWatch] = handler }
            return (nextWatch, cancelled)
        }
        if now { handler() }
        return token
    }

    func remove(_ token: Int) {
        lock.withLock { _ = watches.removeValue(forKey: token) }
    }

    func cancel() {
        let handlers: [() -> Void] = lock.withLock {
            guard !cancelled else { return [] }
            cancelled = true
            defer { watches.removeAll() }
            return Array(watches.values)
        }
        for handler in handlers { handler() }
    }
}
