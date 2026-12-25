import Darwin
import Foundation

/// A CLI-launched stdio peer is not Shepherd's agent. It gets neither the extension socket
/// nor authority to choose an agent. Only the adapter can send RPC to its own host session.
final class ClaudeToolRelay: @unchecked Sendable {
    // The host writes the thread's MCP config before the adapter starts. Share only a UUID, never a path.
    static let idKey = "SHEPHERD_CLAUDE_RELAY_ID"
    static let shared = ClaudeToolRelay(id: ProcessInfo.processInfo.environment[idKey].flatMap(UUID.init(uuidString:)) ?? UUID())
    static func directory(for id: UUID) -> String { "/tmp/sh-claude-\(id.uuidString)" }
    /// Tools that only look. Claude Code runs an MCP tool beside other calls only when it is marked `readOnlyHint`, and
    /// otherwise finishes each call before it starts the next, so three waits asked for together took their sum.
    /// A tool belongs here only if calling it changes nothing and calls may overlap. Left out for that:
    /// `shepherd_child_result` (it takes back the helper's pending notice), and the browser, board drawing and computer use
    /// tools (each shares one page or screen).
    static let readOnly: Set<String> = [
        "agent_list", "agent_read", "agent_wait", "app_list", "app_logs", "automation_list", "board_search", "comment_list", "design_list",
        "design_read", "fleet_hosts", "fleet_read", "fleet_wait", "loop_list", "loop_read", "shepherd_child_agents",
        "system_read", "terminal_list", "terminal_read",
    ]
    private let lock = NSLock()
    private let output = NSLock()
    private let sink: @Sendable (Data) -> Void

    /// What the peer check asks macOS about a process. Tests answer for processes they don't start.
    struct Processes: Sendable {
        var parent: @Sendable (pid_t) -> pid_t?
        var executable: @Sendable (pid_t) -> String?

        static let system = Processes(parent: { pid in
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
            return pid_t(info.pbi_ppid)
        }, executable: { pid in
            var path = [CChar](repeating: 0, count: 4096)
            guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
            return String(decoding: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        })
    }

    private let processes: Processes
    /// Where this program was when the relay started. An update in place replaces the file there while this
    /// adapter runs on, so macOS then names the adapter's own file somewhere else, or nowhere.
    private var program: String?

    init(id: UUID = UUID(), processes: Processes = .system,
         sink: @escaping @Sendable (Data) -> Void = { try? FileHandle.standardOutput.write(contentsOf: $0) }) {
        self.processes = processes
        directory = Self.directory(for: id)
        self.sink = sink
    }
    private var tools = [[String: Any]]()
    private var hidden = Set<String>()
    private var helper = false

    func configureHelper() {
        lock.withLock { helper = true }
        register([])
    }
    private var calls = [String: Any]()
    var peer: FileHandle?
    private var listener: Int32 = -1
    private var ownsDirectory = false
    private let directory: String
    var path: String { directory + "/tools" }

    // Pipes and sockets are interactive: consume the first available bytes instead of
    // waiting for a full buffer while the other side waits for our response.
    static func chunk(_ stream: FileHandle) throws -> Data? {
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = Darwin.read(stream.fileDescriptor, &buffer, buffer.count)
            if count > 0 { return Data(buffer.prefix(count)) }
            if count == 0 { return nil }
            if errno != EINTR { throw POSIXError(.EIO) }
        }
    }

    func start() throws {
        program = processes.executable(getpid())
        guard mkdir(directory, 0o700) == 0 else { throw POSIXError(.EACCES) }
        ownsDirectory = true
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        let fd = listener
        var address = try SessionServer.socketAddress(for: path)
        guard fd >= 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, withUnsafePointer(to: &address, { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }) == 0, listen(fd, 2) == 0 else { stop(); throw POSIXError(.EIO) }
        Thread.detachNewThread { [self] in
            while true {
                let client = accept(fd, nil, nil)
                guard client >= 0 else { return }
                let stream = FileHandle(fileDescriptor: client, closeOnDealloc: true)
                guard let pid = SessionServer.peerProcessID(of: client), admits(pid) else { continue }
                var one: Int32 = 1
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
                lock.withLock { peer = stream }
                var buffer = Data()
                while let bytes = try? Self.chunk(stream) {
                    buffer.append(bytes)
                    while let end = buffer.firstIndex(of: 10) {
                        if let request = try? JSONSerialization.jsonObject(with: buffer[..<end]) as? [String: Any] { receive(request) }
                        buffer.removeSubrange(...end)
                    }
                    if buffer.count > 16 * 1024 * 1024 { break }
                }
                lock.withLock { peer = nil }
                cancelAll()
            }
        }
    }

    // Only the program at our own path, launched directly by our own Claude subprocess, can use the relay. A shell
    // or another MCP server is the subprocess's child too, so the path is what tells them apart.
    func admits(_ pid: pid_t) -> Bool {
        guard let cli = processes.parent(pid), processes.parent(cli) == getpid(), let program else { return false }
        return processes.executable(pid) == program
    }

    func stop() {
        if listener >= 0 { shutdown(listener, SHUT_RDWR); close(listener); listener = -1 }
        guard ownsDirectory else { return }
        ownsDirectory = false
        unlink(path)
        rmdir(directory)
    }

    static func proxy(path: String) throws {
        var address = try SessionServer.socketAddress(for: path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        let stream = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard withUnsafePointer(to: &address, { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }) == 0 else { throw POSIXError(.ECONNREFUSED) }
        Thread.detachNewThread {
            while let data = try? chunk(.standardInput) {
                do { try stream.write(contentsOf: data) } catch { break }
            }
            shutdown(fd, SHUT_WR)
        }
        while let data = try chunk(stream) { try FileHandle.standardOutput.write(contentsOf: data) }
    }

    func register(_ list: [[String: Any]]) {
        lock.withLock {
            tools = list.compactMap { tool in
                guard let name = tool["name"] as? String, let schema = tool["parameters"] as? [String: Any] else { return nil }
                var offer: [String: Any] = ["name": name, "description": tool["description"] as? String ?? "", "inputSchema": schema]
                if Self.readOnly.contains(name) { offer["annotations"] = ["readOnlyHint": true] }
                return offer
            }
            if helper {
                let schema: [String: Any] = ["type": "object", "required": ["message"], "properties": [
                    "message": ["type": "string"], "needsReply": ["type": "boolean"], "short": ["type": "string"],
                    "options": ["type": "array", "items": ["type": "string"]] as [String: Any]
                ] as [String: Any]]
                tools.append(["name": "shepherd_parent_message", "description": "Ask your parent or report a result.", "inputSchema": schema])
            }
        }
    }

    /// Leaves `names` out of what Claude is offered, from its next turn: a goal's tools while no goal runs.
    func hide(_ names: [String]) { lock.withLock { hidden = Set(names) } }

    var offered: [[String: Any]] { lock.withLock { visible } }
    private var visible: [[String: Any]] { tools.filter { !hidden.contains($0["name"] as? String ?? "") } }

    func emit(_ frame: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: frame) else { return }
        data.append(10)
        output.withLock { sink(data) }
    }

    private func reply(_ id: Any, _ result: [String: Any], error: Bool = false) {
        let frame: [String: Any] = ["jsonrpc": "2.0", "id": id, error ? "error" : "result": result]
        // Sorted, so a restarted adapter offers the same tools in the same bytes.
        guard var data = try? JSONSerialization.data(withJSONObject: frame, options: .sortedKeys) else { return }
        data.append(10)
        try? peer?.write(contentsOf: data)
    }

    func receive(_ frame: [String: Any]) {
        let params = frame["params"] as? [String: Any] ?? [:]
        lock.withLock {
            let method = frame["method"] as? String
            if method == "notifications/cancelled", let id = params["requestId"] as? NSObject,
               let key = calls.first(where: { id.isEqual($0.value) })?.key {
                calls[key] = nil
                emit(["type": "tool_cancel", "id": key])
            }
            guard let id = frame["id"] else { return }
            switch method {
            case "initialize": reply(id, ["protocolVersion": params["protocolVersion"] as? String ?? "2024-11-05",
                                           "capabilities": ["tools": [String: Any]()], "serverInfo": ["name": "shepherd", "version": "1"]])
            case "ping": reply(id, [:])
            case "tools/list": reply(id, ["tools": visible])
            case "tools/call":
                guard let name = params["name"] as? String, tools.contains(where: { $0["name"] as? String == name }) else {
                    return reply(id, ["code": -32602, "message": "Unknown Shepherd tool."], error: true)
                }
                if helper, name == "shepherd_parent_message", let args = params["arguments"] as? [String: Any],
                   let message = args["message"] as? String, !message.isEmpty {
                    // HostChildren reads this record from tool_execution_end, never a direct user request.
                    var record: [String: Any] = ["shepherdParentMessage": message, "needsReply": args["needsReply"] as? Bool ?? false]
                    record["short"] = args["short"] as? String
                    record["options"] = args["options"] as? [String]
                    if let data = try? JSONSerialization.data(withJSONObject: record) {
                        return reply(id, ["content": [["type": "text", "text": String(decoding: data, as: UTF8.self)]]])
                    }
                }
                let key = UUID().uuidString
                calls[key] = id
                var request: [String: Any] = ["type": "tool_request", "id": key, "toolName": name, "arguments": params["arguments"] as? [String: Any] ?? [:]]
                // Claude Code names the tool_use behind an MCP call in `_meta`; it ties a helper's card to that call.
                if let use = (params["_meta"] as? [String: Any])?["claudecode/toolUseId"] as? String, !use.isEmpty {
                    request["toolCallId"] = use
                }
                emit(request)
            default: reply(id, ["code": -32601, "message": "Method not found."], error: true)
            }
        }
    }

    func answer(_ frame: [String: Any]) {
        lock.withLock {
            guard let key = frame["id"] as? String, let id = calls.removeValue(forKey: key) else { return }
            let blocks = frame["content"] as? [[String: Any]] ?? [["type": "text", "text": frame["content"] as? String ?? ""]]
            reply(id, ["content": blocks, "isError": frame["isError"] as? Bool ?? false])
        }
    }

    func cancelAll() {
        lock.withLock {
            for (key, id) in calls {
                emit(["type": "tool_cancel", "id": key])
                reply(id, ShepherdToolServer.callResult([.text("The turn stopped.")], isError: true))
            }
            calls.removeAll()
        }
    }
}
