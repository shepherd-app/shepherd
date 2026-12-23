import Darwin
import Foundation

/// One process group and JSON-RPC session per server. The blocking exchange runs on a
/// dispatch worker, not the cooperative pool. Negative ids identify calls; positive ids
/// belong to the native initialization and paginated discovery exchange.
final class ThreadMCPStdio: ThreadMCPConnection, @unchecked Sendable {
    private typealias Failure = LoopMCP.Failure
    private struct Pending {
        let deadline: ContinuousClock.Instant
        let continuation: CheckedContinuation<Data, Error>
    }
    private let lock = NSLock()
    private var pending: [Int: Pending] = [:]
    private var nextID = 0
    private var outgoing = Data()
    private var closed = false
    /// Ends the pump's idle poll. Open only while `pump` runs, and touched only under `lock`,
    /// so a late write never reaches a reused descriptor.
    private var wakeFD: Int32 = -1
    /// Wakes the pump when the leader exits, which a helper holding its pipes would hide.
    private var exitWatch: (any DispatchSourceProcess)?
    private var exiting = false
    private let timeout: Duration
    private static let limit = LoopMCP.outputLimit

    private let command: [String]
    private let folder: URL
    private let environment: [String: String]

    init(command: [String], folder: URL, environment: [String: String], timeout: TimeInterval) {
        self.command = command
        self.folder = folder
        self.environment = environment
        self.timeout = .seconds(timeout)
    }

    func close() { lock.withLock { closed = true; wake() } }

    /// Call under `lock`, after the change. A full pipe has already woken the pump.
    private func wake() {
        var byte: UInt8 = 0
        if wakeFD >= 0 { _ = Darwin.write(wakeFD, &byte, 1) }
    }

    private func enqueue(_ frame: Data) throws {
        guard !closed else { throw CancellationError() }
        guard frame.count <= Self.limit - outgoing.count else { throw Failure("The MCP request exceeded the input limit.") }
        outgoing.append(frame)
        wake()
    }

    private func cancel(_ id: Int, reason: Error) {
        lock.withLock {
            guard let call = pending.removeValue(forKey: id) else { return }
            call.continuation.resume(throwing: reason)
            let notice = NativeMCP.Exchange()
            try? enqueue(notice.frame("notifications/cancelled", ["requestId": id], notification: true))
        }
    }

    func request(method: String, params: Data) async throws -> Data {
        let id = lock.withLock { nextID -= 1; return nextID }
        var exchange = NativeMCP.Exchange()
        exchange.id = id
        guard let object = try JSONSerialization.jsonObject(with: params) as? [String: Any] else { throw Failure("Invalid MCP parameters.") }
        let frame = try exchange.frame(method, object)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock {
                    do {
                        try Task.checkCancellation()
                        guard pending.count < 256 else { throw Failure("Too many concurrent MCP calls.") }
                        try enqueue(frame)
                        pending[id] = Pending(deadline: .now + timeout, continuation: continuation)
                    } catch { continuation.resume(throwing: error) }
                }
            }
        } onCancel: { self.cancel(id, reason: CancellationError()) }
    }

    private func drain() throws -> Data {
        let expired = lock.withLock { pending.compactMap { $1.deadline <= .now ? $0 : nil } }
        for id in expired { cancel(id, reason: NativeMCP.timedOut) }
        return try lock.withLock {
            guard !closed else { throw CancellationError() }
            defer { outgoing = Data() }
            return outgoing
        }
    }

    private func finish(_ error: Error) {
        lock.withLock {
            closed = true
            for call in pending.values { call.continuation.resume(throwing: error) }
            pending.removeAll()
        }
    }

    func run(publish: @escaping @Sendable (ThreadMCPCatalog) -> Void) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
                DispatchQueue.global(qos: .utility).async { [self] in
                    do {
                        try pump(publish)
                        throw Failure("The MCP server stopped.")
                    } catch {
                        finish(error)
                        done.resume(throwing: error)
                    }
                }
            }
        } onCancel: { self.close() }
    }

    private func pump(_ publish: @escaping @Sendable (ThreadMCPCatalog) -> Void) throws {
        var resources = false, instructions: String?
        var exchange = NativeMCP.Exchange(catalog: true)
        var deadline = ContinuousClock.now + timeout
        var buffer = Data(), listed = 0, changed = false
        func listAgain() throws -> Data {
            let next = exchange.id
            exchange = NativeMCP.Exchange(catalog: true)
            exchange.id = next
            deadline = .now + timeout
            listed = 0
            changed = false
            return try exchange.frame("tools/list", [:])
        }
        var wakePipe: [Int32] = [-1, -1]
        guard pipe(&wakePipe) == 0 else { throw Failure("Couldn't start the MCP server.") }
        for fd in wakePipe {
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        }
        lock.withLock { wakeFD = wakePipe[1] }
        defer {
            lock.withLock {
                exitWatch?.cancel()
                exitWatch = nil
                wakeFD = -1
            }
            for fd in wakePipe { Darwin.close(fd) }
        }
        _ = try BoundedCommand.run(command, directory: folder, directoryFD: nil, environment: environment,
            input: try exchange.initialize(), timeout: 86_400, outputLimit: Self.limit, exchange: { [self] chunk in
                buffer.append(chunk)
                var response = Data()
                while let end = buffer.firstIndex(of: 10) {
                    let line = buffer.prefix(upTo: end)
                    guard line.count <= Self.limit else { throw Failure("The MCP reply exceeded the output limit.") }
                    buffer.removeSubrange(...end)
                    guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
                    if let method = message["method"] as? String {
                        if method == "notifications/tools/list_changed" { changed = true }
                        if let id = message["id"] {
                            var reply: [String: Any] = ["jsonrpc": "2.0", "id": id]
                            if method == "ping" { reply["result"] = [String: Any]() }
                            else { reply["error"] = ["code": -32601, "message": "Unsupported method"] }
                            response.append(try JSONSerialization.data(withJSONObject: reply)); response.append(10)
                        }
                    } else if let id = message["id"] as? Int, id < 0 {
                        if let call = lock.withLock({ pending.removeValue(forKey: id) }) {
                            if let reply = message["result"] as? [String: Any], message["error"] == nil,
                               let result = try? JSONSerialization.data(withJSONObject: reply) { call.continuation.resume(returning: result) }
                            else { call.continuation.resume(throwing: NativeMCP.refusal(message)) }
                        }
                    } else if exchange.result == nil, message["id"] as? Int == exchange.id {
                        listed += line.count
                        guard listed <= Self.limit else { throw Failure("The MCP catalog exceeded the output limit.") }
                        if exchange.id == 1, let hello = message["result"] as? [String: Any] {
                            resources = (hello["capabilities"] as? [String: Any])?["resources"] is [String: Any]
                            instructions = hello["instructions"] as? String
                        }
                        for frame in try exchange.receive(line) { response.append(frame) }
                        if let result = exchange.result {
                            publish(ThreadMCPCatalog(tools: result, hasResources: resources, instructions: instructions))
                        }
                    }
                    if changed, exchange.result != nil { response.append(try listAgain()) }
                }
                guard buffer.count <= Self.limit else { throw Failure("The MCP reply exceeded the output limit.") }
                return response
            }, streamInput: { [self] in
                if exchange.result == nil, ContinuousClock.now >= deadline { throw NativeMCP.timedOut }
                return try drain()
            }, wake: wakePipe[0], wakeBy: { [self] in
                lock.withLock { () -> ContinuousClock.Instant? in
                    // The exit event can arrive just before the leader can be reaped.
                    if exiting { return ContinuousClock.now + .seconds(1) }
                    let call = pending.values.map(\.deadline).min()
                    guard exchange.result == nil else { return call }
                    return min(call ?? deadline, deadline)
                }
            }, didSpawn: { [self] pid in
                let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global(qos: .utility))
                source.setEventHandler { [self] in lock.withLock { exiting = true; wake() } }
                lock.withLock { exitWatch = source }
                source.activate()
            })
    }
}
