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
                        output.result(id, ["content": [["type": "text", "text": try tool.run(arguments, host)]], "isError": false])
                    } catch {
                        output.result(id, ["content": [["type": "text", "text": "\(error)"]], "isError": true])
                    }
                }
            default:
                output.error(id, code: -32601, message: "Method not found: \(method)")
            }
        }
        exit(0)
    }

    /// Stdout, one JSON-RPC message per line, whole.
    private final class Output: @unchecked Sendable {
        private let lock = NSLock()

        func result(_ id: Any, _ result: [String: Any]) { write(["jsonrpc": "2.0", "id": id, "result": result]) }

        func error(_ id: Any, code: Int, message: String) {
            write(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
        }

        private func write(_ object: [String: Any]) {
            guard var data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else { return }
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
    var run: @Sendable (_ arguments: [String: Any], _ host: HostSocket) throws -> String

    var schema: Any {
        (try? JSONSerialization.jsonObject(with: Data(parameters.utf8))) ?? ["type": "object", "properties": [String: Any]()]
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
final class HostSocket: @unchecked Sendable {
    /// What most requests may take; thread creation and process teardown take `peerTimeout`.
    static let requestTimeout: TimeInterval = 15
    static let peerTimeout: TimeInterval = 130

    let agentID: String
    /// How many times the host's connection has closed, so a call that waits can tell it lost the host meanwhile.
    var connectionLosses: Int { lock.withLock { losses } }
    private let path: String
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var nextID = 1
    private var losses = 0
    private var waiting: [Int: (semaphore: DispatchSemaphore, reply: [String: Any]?)] = [:]

    init(path: String, agentID: String) {
        self.path = path
        self.agentID = agentID
    }

    /// Sends `payload` with this agent's id and waits for its reply. A reply that is an error, or whose result names a
    /// code, throws what the host said.
    func request(_ payload: [String: Any], timeout: TimeInterval = HostSocket.requestTimeout) throws -> [String: Any] {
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
        let arrived = semaphore.wait(timeout: .now() + timeout) == .success
        let reply = lock.withLock { waiting.removeValue(forKey: id)?.reply }
        guard arrived, let reply else {
            if !arrived { post(["type": "cancelAgentRequest", "id": id]) }
            throw ToolFailure(arrived ? "Shepherd is not reachable." : "Shepherd request timeout (timeout)", code: arrived ? "disconnected" : "timeout")
        }
        let result = reply["result"] as? [String: Any]
        if reply["type"] as? String == "error" || result?["code"] is String {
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
        guard !path.isEmpty, !agentID.isEmpty else { throw ToolFailure("This thread is not running under Shepherd.") }
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw ToolFailure("Shepherd is not reachable.", code: "disconnected") }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            close(descriptor)
            throw ToolFailure("Shepherd's socket path is too long.")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else {
            close(descriptor)
            throw ToolFailure("Shepherd is not reachable.", code: "disconnected")
        }
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        fd = descriptor
        _ = writeLocked(["type": "helloAgent", "agentID": agentID])
        Thread.detachNewThread { [weak self] in self?.read(descriptor) }
    }

    private func writeLocked(_ object: [String: Any]) -> Bool {
        guard var data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else { return false }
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
                guard let reply = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let id = reply["id"] as? Int else { continue }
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
            close(descriptor)
            for waiter in waiting.values where waiter.reply == nil { waiter.semaphore.signal() }
        }
    }
}
