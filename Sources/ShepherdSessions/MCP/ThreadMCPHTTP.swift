import Foundation

/// Own one initialized Streamable HTTP server for the life of the configured thread.
/// Discovery has the positive id sequence; concurrent calls use distinct negative ids.
final class ThreadMCPHTTP: ThreadMCPConnection, @unchecked Sendable {
    private typealias HTTP = NativeMCP.HTTP
    private typealias Failure = LoopMCP.Failure
    private let http: HTTP
    private let lock = NSLock()
    private var closed = false
    private var discovery: Task<Void, Error>?
    private var active: Active?
    private var nextID = 0
    private var calls: [Int: Task<Data, Error>] = [:]

    private struct Active: Sendable {
        let connection: HTTP.Connection
        let changes: AsyncStream<Void>.Continuation
    }

    init(url: URL, headers: [String: String], signIn: KestrelMCP.SignIn?, home: PiHome, timeout: TimeInterval,
         providerToken: (@Sendable () async throws -> String)? = nil) {
        http = HTTP(url: url, headers: headers, signIn: signIn, home: home, timeout: timeout, providerToken: providerToken)
    }

    func close() {
        let pending = lock.withLock { () -> (Task<Void, Error>?, [Task<Data, Error>]) in
            closed = true
            return (discovery, Array(calls.values))
        }
        pending.0?.cancel()
        for call in pending.1 { call.cancel() }
    }

    func run(publish: @escaping @Sendable (ThreadMCPCatalog) -> Void) async throws {
        let task = try lock.withLock {
            guard !closed, discovery == nil else { throw CancellationError() }
            let task = Task { try await self.discover(publish: publish) }
            discovery = task
            return task
        }
        let result = await withTaskCancellationHandler { await task.result } onCancel: { self.close() }
        close()
        // A credential lookup can still be unwinding on another task. No one may
        // create another data task once URLSession has been invalidated.
        let pending = lock.withLock {
            discovery = nil
            return Array(calls.values)
        }
        for call in pending { _ = await call.result }
        http.session.invalidateAndCancel()
        try result.get()
    }

    private func discover(publish: @escaping @Sendable (ThreadMCPCatalog) -> Void) async throws {
        var lastStart: ContinuousClock.Instant?
        while true {
            try Task.checkCancellation()
            // Bound retries when a server accepts initialize but immediately expires
            // every session (including a misconfigured GET notification route).
            if let lastStart { try await Task.sleep(until: lastStart + .seconds(1), clock: .continuous) }
            lastStart = .now
            let changes = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let initial = try await http.perform(call: nil, catalog: true) { changes.continuation.yield(()) }
            let active = Active(connection: initial.connection, changes: changes.continuation)
            async let _: Void = listen(active)
            var expired = false
            defer {
                changes.continuation.finish()
                let pending = lock.withLock {
                    self.active = nil
                    return Array(calls.values)
                }
                for call in pending { call.cancel() }
                if !expired { http.terminate(active.connection) }
            }
            try Task.checkCancellation()
            lock.withLock { self.active = active }
            func catalog(_ tools: Data) {
                publish(ThreadMCPCatalog(tools: tools, hasResources: active.connection.hasResources, instructions: active.connection.instructions))
            }
            catalog(initial.result)
            var id = initial.nextID
            for await _ in changes.stream {
                try Task.checkCancellation()
                do {
                    let reply = try await http.perform(call: nil, catalog: true, connection: active.connection, id: id) {
                        changes.continuation.yield(())
                    }
                    try Task.checkCancellation()
                    id = reply.nextID
                    catalog(reply.result)
                } catch is HTTP.Expired { break }
            }
            expired = !Task.isCancelled
            // A 404 invalidates only its own generation. Reinitialize the catalog, never
            // replay a tool invocation that might have had side effects.
        }
    }

    private func listen(_ active: Active) async {
        guard active.connection.listChanged else { return }
        while !Task.isCancelled {
            do {
                guard try await http.listen(active.connection, changed: { active.changes.yield(()) }) else { return }
            } catch is HTTP.Expired {
                active.changes.finish()
                return
            } catch is URLError {
                // An idle stream may time out independently of healthy POSTs.
            } catch { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
        }
    }

    func request(method: String, params: Data) async throws -> Data {
        try Task.checkCancellation()
        let (id, task) = try lock.withLock { () -> (Int, Task<Data, Error>) in
            guard !closed, let active else { throw CancellationError() }
            guard calls.count < 256 else { throw Failure("Too many concurrent MCP calls.") }
            nextID -= 1
            let id = nextID
            let task = Task { [http] in
                do {
                    let reply = try await http.request(method: method, params: params, connection: active.connection, id: id) {
                        active.changes.yield(())
                    }
                    try Task.checkCancellation()
                    return reply
                } catch is HTTP.Expired {
                    active.changes.finish()
                    throw Failure("The MCP session expired. Search again.")
                } catch {
                    try Task.checkCancellation()
                    throw error
                }
            }
            calls[id] = task
            return (id, task)
        }
        defer { lock.withLock { calls[id] = nil } }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
}
