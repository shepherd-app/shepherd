import Foundation
import ShepherdCore

/// Shepherd's tools for a thread on a harness other than pi, served as an MCP server on stdio
/// (`Shepherd --tools-mcp`). A harness starts it as it starts any MCP server; it reaches the host over the extension
/// socket, as pi's extensions do (`SHEPHERD_SOCKET`, `SHEPHERD_AGENT_ID`), so the host answers both alike and no
/// harness needs anything of its own to offer these tools.
///
/// The tools are `ShepherdTools.all`: each is its definition and what it asks the host, as its extension's is.
public enum ShepherdToolServer {
    /// The argument that makes Shepherd's executable serve the tools instead of starting the app.
    public static let argument = "--tools-mcp"

    public static var requested: Bool { CommandLine.arguments.dropFirst().first == argument }

    /// Serves until stdin closes, then exits.
    public static func main() -> Never {
        let environment = ProcessInfo.processInfo.environment
        if let path = environment[MuseToolChannel.pathKey] {
            MuseToolChannel.forward(path: path, environment: environment)
        }
        let host = HostSocket(path: environment["SHEPHERD_SOCKET"] ?? "", agentID: environment["SHEPHERD_AGENT_ID"] ?? "")
        let tools = ShepherdTools.all
        let output = Output()
        let calls = DispatchQueue(label: "shepherd.tools.calls", attributes: .concurrent)
        while let line = readLine(strippingNewline: true) {
            guard let data = line.data(using: .utf8), let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = message["method"] as? String else { continue }
            // A notification has no id and gets no answer.
            guard let id = message["id"] else { continue }
            let params = message["params"] as? [String: Any] ?? [:]
            switch method {
            case "initialize":
                output.result(id, ["protocolVersion": params["protocolVersion"] as? String ?? "2024-11-05",
                                   "capabilities": ["tools": [String: Any]()],
                                   "serverInfo": ["name": "shepherd", "version": "1"]])
            case "ping":
                output.result(id, [String: Any]())
            case "tools/list":
                output.result(id, ["tools": tools.map { ["name": $0.name, "description": $0.description, "inputSchema": $0.schema] }])
            case "tools/call":
                let name = params["name"] as? String ?? ""
                let arguments = params["arguments"] as? [String: Any] ?? [:]
                guard let tool = tools.first(where: { $0.name == name }) else {
                    output.error(id, code: -32602, message: "Unknown tool: \(name)")
                    continue
                }
                // One call never holds up another: a tool may wait on the host for minutes.
                calls.async {
                    do {
                        output.result(id, callResult(try tool.call(arguments, host)))
                    } catch {
                        output.result(id, callResult([.text("\(error)")], isError: true))
                    }
                }
            default:
                output.error(id, code: -32601, message: "Method not found: \(method)")
            }
        }
        ShepherdTools.shutdown()
        exit(0)
    }

    /// A `tools/call` result: the tool's blocks as they are, so a picture reaches the harness as a picture.
    static func callResult(_ content: [ToolContent], isError: Bool = false) -> [String: Any] {
        ["content": content.map(\.json), "isError": isError]
    }

    /// Stdout, one JSON-RPC message per line, whole.
    private final class Output: @unchecked Sendable {
        private let lock = NSLock()

        func result(_ id: Any, _ result: [String: Any]) { write(["jsonrpc": "2.0", "id": id, "result": result]) }

        func error(_ id: Any, code: Int, message: String) {
            write(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
        }

        private func write(_ object: [String: Any]) {
            // An object that is no JSON would end this process, not throw.
            guard JSONSerialization.isValidJSONObject(object), var data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else { return }
            data.append(10)
            lock.withLock { FileHandle.standardOutput.write(data) }
        }
    }
}

/// One of Shepherd's tools as a harness is offered it: what its extension registers with pi, and what it asks the host.
public struct ShepherdTool: Sendable {
    public var name: String
    public var description: String
    /// Its parameters, as JSON Schema's source.
    var parameters: String
    /// Asks the host and answers what the model reads. What it throws the model reads as the tool's failure.
    var call: @Sendable (_ arguments: [String: Any], _ host: HostSocket) throws -> [ToolContent]

    /// A tool that answers in words.
    init(name: String, description: String, parameters: String,
         run: @escaping @Sendable (_ arguments: [String: Any], _ host: HostSocket) throws -> String) {
        self.init(name: name, description: description, parameters: parameters, call: { arguments, host in [.text(try run(arguments, host))] })
    }

    private init(name: String, description: String, parameters: String,
                 call: @escaping @Sendable (_ arguments: [String: Any], _ host: HostSocket) throws -> [ToolContent]) {
        self.name = name
        self.description = description
        self.parameters = parameters
        self.call = call
    }

    /// A tool that answers in blocks: words and pictures, as a screenshot or a board's render is.
    static func blocks(name: String, description: String, parameters: String,
                       call: @escaping @Sendable (_ arguments: [String: Any], _ host: HostSocket) throws -> [ToolContent]) -> ShepherdTool {
        ShepherdTool(name: name, description: description, parameters: parameters, call: call)
    }

    var schema: Any {
        (try? JSONSerialization.jsonObject(with: Data(parameters.utf8))) ?? ["type": "object", "properties": [String: Any]()]
    }
}

/// One block of what a tool answers, as MCP carries it: `{"type":"text","text":...}` or
/// `{"type":"image","data":<base64>,"mimeType":...}`.
public enum ToolContent: Sendable, Equatable {
    case text(String)
    case image(data: String, mimeType: String)

    var json: [String: Any] {
        switch self {
        case .text(let text): ["type": "text", "text": text]
        case .image(let data, let mimeType): ["type": "image", "data": data, "mimeType": mimeType]
        }
    }
}

/// What a tool's request to the host failed with: the model reads the message.
struct ToolFailure: Error, CustomStringConvertible {
    var description: String
    var code: String?
    /// What the host said, without the code the description adds; nil for a failure that is not the host's answer.
    var hostMessage: String?

    init(_ description: String, code: String? = nil, hostMessage: String? = nil) {
        self.description = description
        self.code = code
        self.hostMessage = hostMessage
    }
}

/// The host's extension socket for one agent: newline-delimited JSON, a request answered by the reply with its id.
/// It connects at the first request and again after the host restarts.
///
/// The tool server (`ShepherdToolServer`) dials the socket's path; the host's own tools for a Kestrel thread
/// (`ShepherdHostTools`) take each connection from the server, already bound to that thread, and close for good with it.
final class HostSocket: @unchecked Sendable {
    /// What most requests may take; thread creation and process teardown take `peerTimeout`.
    static let requestTimeout: TimeInterval = 15
    static let peerTimeout: TimeInterval = 130

    let agentID: String
    /// The channel the browser tools use. The host serves a browser request only on a connection that registered as the
    /// agent's browser (`helloBrowser`), and a connection that registered as the agent does not, so it has its own.
    let browser: HostSocket?
    /// How many times the host's connection has closed, so a call that waits can tell it lost the host meanwhile.
    var connectionLosses: Int { lock.withLock { losses } }
    /// The computer use driver this thread's calls run: the process's own in the tool server, one per thread in the host.
    let computerUse: ComputerUse.Session
    private let path: String
    /// Makes a connection already bound to the thread, in place of dialing `path`.
    private let connector: (@Sendable () throws -> Int32)?
    /// What a new connection registers as first.
    private let hello: String
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var nextID = 1
    private var losses = 0
    /// Closed for good (`close()`): no request connects again.
    private var closed = false
    private var waiting: [Int: (semaphore: DispatchSemaphore, reply: [String: Any]?)] = [:]

    init(path: String, agentID: String) {
        self.path = path
        self.agentID = agentID
        hello = "helloAgent"
        connector = nil
        computerUse = ComputerUse.session
        browser = HostSocket(path: path, agentID: agentID, hello: "helloBrowser", connector: nil, computerUse: computerUse)
    }

    /// The host's own channel for a thread: each connection is one `connect` returns.
    init(agentID: String, computerUse: ComputerUse.Session, connect: @escaping @Sendable () throws -> Int32) {
        path = ""
        self.agentID = agentID
        hello = "helloAgent"
        connector = connect
        self.computerUse = computerUse
        browser = HostSocket(path: "", agentID: agentID, hello: "helloBrowser", connector: connect, computerUse: computerUse)
    }

    private init(path: String, agentID: String, hello: String, connector: (@Sendable () throws -> Int32)?, computerUse: ComputerUse.Session) {
        self.path = path
        self.agentID = agentID
        self.hello = hello
        self.connector = connector
        self.computerUse = computerUse
        browser = nil
    }

    /// Connects now, not at the first request: the host reaches the agent on this channel (another thread's message).
    func open() {
        lock.withLock { _ = try? connectLocked() }
    }

    /// Ends both channels for good: what waits on the host fails, and no request connects again.
    func close() {
        lock.withLock {
            closed = true
            if fd >= 0 { Darwin.shutdown(fd, SHUT_RDWR) }
        }
        browser?.close()
    }

    /// Sends `payload` with this agent's id and waits for its reply. A reply that is an error, or whose result names a
    /// code, throws what the host said.
    ///
    /// `timeoutMessage` is what a request that got no answer says; `codedResultsFail` is false for a reply whose `result` is
    /// the answer itself (a field of it called `code` is not a failure then).
    func request(_ payload: [String: Any], timeout: TimeInterval = HostSocket.requestTimeout, timeoutMessage: String = "Shepherd request timeout",
                 codedResultsFail: Bool = true) throws -> [String: Any] {
        // A call the host stopped (`ToolCallCancellation`) stops waiting at once.
        let cancellation = ToolCallCancellation.current
        try cancellation?.check()
        let semaphore = DispatchSemaphore(value: 0)
        let id: Int = try lock.withLock {
            try connectLocked()
            let id = nextID
            nextID += 1
            waiting[id] = (semaphore, nil)
            var message = payload
            message["id"] = id
            message["agentID"] = agentID
            guard writeLocked(message) else {
                waiting[id] = nil
                throw ToolFailure("Shepherd is not reachable.", code: "disconnected")
            }
            return id
        }
        let watch = cancellation?.onCancel { semaphore.signal() }
        let arrived = semaphore.wait(timeout: .now() + timeout) == .success
        if let watch { cancellation?.remove(watch) }
        let stopped = cancellation?.isCancelled == true
        let reply = lock.withLock { waiting.removeValue(forKey: id)?.reply }
        guard arrived, let reply, !stopped else {
            // Only an agent's own channel can cancel what it asked.
            if (!arrived || stopped) && hello == "helloAgent" { post(["type": "cancelAgentRequest", "id": id]) }
            try cancellation?.check()
            throw ToolFailure(arrived ? "Shepherd is not reachable." : "\(timeoutMessage) (timeout)", code: arrived ? "disconnected" : "timeout")
        }
        let result = reply["result"] as? [String: Any]
        if reply["type"] as? String == "error" || (codedResultsFail && result?["code"] is String) {
            let message = result?["text"] as? String ?? reply["message"] as? String ?? "request failed"
            let code = result?["code"] as? String ?? reply["code"] as? String
            // The extension's failure reads "<message> (<code>)".
            throw ToolFailure(code.map { "\(message) (\($0))" } ?? message, code: code, hostMessage: message)
        }
        return reply
    }

    /// Sends a message the host does not answer.
    func post(_ payload: [String: Any]) {
        lock.withLock {
            guard (try? connectLocked()) != nil else { return }
            var message = payload
            message["agentID"] = agentID
            _ = writeLocked(message)
        }
    }

    private func connectLocked() throws {
        guard fd < 0 else { return }
        guard !closed else { throw ToolFailure("This thread has stopped.", code: "disconnected") }
        let descriptor = try connector?() ?? dialLocked()
        fd = descriptor
        _ = writeLocked(["type": hello, "agentID": agentID])
        Thread.detachNewThread { [weak self] in self?.read(descriptor) }
    }

    /// A new connection to the socket's path.
    private func dialLocked() throws -> Int32 {
        guard !path.isEmpty, !agentID.isEmpty else { throw ToolFailure("This thread is not running under Shepherd.") }
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw ToolFailure("Shepherd is not reachable.", code: "disconnected") }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            Darwin.close(descriptor)
            throw ToolFailure("Shepherd's socket path is too long.")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else {
            Darwin.close(descriptor)
            throw ToolFailure("Shepherd is not reachable.", code: "disconnected")
        }
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        return descriptor
    }

    private func writeLocked(_ object: [String: Any]) -> Bool {
        guard JSONSerialization.isValidJSONObject(object), var data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else { return false }
        data.append(10)
        var sent = 0
        while sent < data.count {
            let n = data.withUnsafeBytes { write(fd, $0.baseAddress! + sent, data.count - sent) }
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { return false }
            sent += n
        }
        return true
    }

    /// What the host sends an agent's channel unasked (`ExtensionReply.message`, `.agentRequest`).
    static let pushes: Set<String> = ["message", "agentRequest"]

    /// Where another thread's report goes (`delivery: report`): context the thread reads without a turn, as the panes
    /// extension gives pi (`ShepherdHostTools` sends it to Kestrel). The text, and the delivery's id (0 for none). Nil drops it.
    var onReport: (@Sendable (_ text: String, _ deliveryID: Int) -> Void)? {
        get { lock.withLock { reportHandler } }
        set { lock.withLock { reportHandler = newValue } }
    }
    private var reportHandler: (@Sendable (String, Int) -> Void)?

    /// Takes a push as the panes extension does: another thread's task message is taken, so the host gives it to the thread
    /// as its next message (`peerMessageReceived`); a report goes to `onReport`. Live requests for a harness's thread are
    /// the host's own to serve (`SessionServer.answerHarnessCoordination`), so none arrives here.
    private func pushed(_ type: String, _ push: [String: Any]) {
        guard type == "message", let text = push["text"] as? String else { return }
        let id = push["id"] as? Int ?? 0
        switch push["delivery"] as? String {
        case nil, "task":
            guard id > 0 else { return }
            post(["type": "peerMessageReceived", "deliveryID": id])
        case "report":
            onReport?(text, id)
        default:
            return
        }
    }

    /// Reads replies until the host closes, then fails whatever still waits so its tool says so.
    private func read(_ descriptor: Int32) {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = Darwin.read(descriptor, &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { break }
            buffer.append(contentsOf: chunk[0..<n])
            while let newline = buffer.firstIndex(of: 10) {
                let line = buffer[buffer.startIndex..<newline]
                buffer.removeSubrange(buffer.startIndex...newline)
                guard let reply = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
                // What the host pushes to the agent is no reply, whatever id it carries.
                if hello == "helloAgent", let type = reply["type"] as? String, Self.pushes.contains(type) {
                    pushed(type, reply)
                    continue
                }
                guard let id = reply["id"] as? Int else { continue }
                lock.withLock {
                    guard let waiter = waiting[id] else { return }
                    waiting[id] = (waiter.semaphore, reply)
                    waiter.semaphore.signal()
                }
            }
        }
        lock.withLock {
            if fd == descriptor { fd = -1 }
            losses += 1
            Darwin.close(descriptor)
            for waiter in waiting.values where waiter.reply == nil { waiter.semaphore.signal() }
        }
    }
}
