import Foundation
import ShepherdProtocol

extension NativeMCP {
    // Allow isolated tests to intercept both transport and OAuth requests, including HTTPS,
    // without changing URLProtocol registration for other sessions or trusting a test CA.
    @TaskLocal static var httpProtocol: URLProtocol.Type?

    static func ephemeralConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        if let httpProtocol { configuration.protocolClasses = [httpProtocol] }
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        return configuration
    }

    /// A configured server gets its own ephemeral session. Never forward a configured header,
    /// session id or bearer token to a redirect target.
    private final class DirectOnly: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static func http(_ url: URL, headers: [String: String], signIn: KestrelMCP.SignIn?, home: PiHome,
                     call: LoopMCP.Request?, timeout: TimeInterval, catalog: Bool = false,
                     providerToken: (@Sendable () async throws -> String)? = nil) async throws -> Data {
        let http = HTTP(url: url, headers: headers, signIn: signIn, home: home, timeout: timeout, providerToken: providerToken)
        defer { http.session.invalidateAndCancel() }
        return try await http.perform(call: call, catalog: catalog).result
    }

    /// The negotiated fields belong to one initialization, not to the URL. A call takes a
    /// snapshot so a late reply can never update another call's id, deadline or credentials.
    struct HTTP: Sendable {
        struct Connection: Sendable {
            var id: String?
            var version: String?
            var listChanged = false
            var hasResources = false
            var instructions: String?
            var cleanup: URLRequest?
        }
        struct Reply: Sendable {
            let result: Data
            let connection: Connection
            let nextID: Int
        }
        struct Expired: Error {}
        let session: URLSession
        let url: URL
        let headers: [String: String]
        let signIn: KestrelMCP.SignIn?
        let home: PiHome
        let timeout: TimeInterval
        let providerToken: (@Sendable () async throws -> String)?

        init(url: URL, headers: [String: String], signIn: KestrelMCP.SignIn?, home: PiHome, timeout: TimeInterval,
             providerToken: (@Sendable () async throws -> String)?) {
            self.url = url
            self.headers = headers
            self.signIn = signIn
            self.home = home
            self.timeout = timeout
            self.providerToken = providerToken
            session = Self.directSession()
        }

        private static func directSession(resourceTimeout: TimeInterval? = nil) -> URLSession {
            let configuration = NativeMCP.ephemeralConfiguration()
            if let resourceTimeout { configuration.timeoutIntervalForResource = resourceTimeout }
            return URLSession(configuration: configuration, delegate: DirectOnly(), delegateQueue: nil)
        }

        /// Include auth lookup, every page, and a server that trickles bytes indefinitely
        /// in one budget. URLSession's per-request timeout alone only bounds inactivity.
        func perform(call: LoopMCP.Request?, catalog: Bool, connection: Connection = Connection(), id: Int = 1,
                     changed: @escaping @Sendable () -> Void = {}) async throws -> Reply {
            try await withinDeadline {
                try await exchange(call: call, catalog: catalog, connection: connection, id: id, changed: changed)
            }
        }

        private func withinDeadline<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
            guard timeout > 0 else { throw timedOut }
            return try await withThrowingTaskGroup(of: T.self) { tasks in
                tasks.addTask(operation: operation)
                tasks.addTask {
                    try await Task.sleep(for: .seconds(timeout))
                    throw timedOut
                }
                defer { tasks.cancelAll() }
                do { return try await tasks.next()! }
                catch URLError.timedOut { throw timedOut }
            }
        }

        func request(method: String, params: Data, connection: Connection, id: Int,
                     changed: @escaping @Sendable () -> Void) async throws -> Data {
            try await withinDeadline {
                guard params.count <= LoopMCP.outputLimit,
                      let object = try JSONSerialization.jsonObject(with: params) as? [String: Any] else {
                    throw Failure("Invalid MCP request parameters.")
                }
                let frame = try Exchange(id: id).frame(method, object)
                guard frame.count <= LoopMCP.outputLimit else { throw Failure("The MCP request exceeded the input limit.") }
                var dispatched: URLRequest?
                defer { if Task.isCancelled, let dispatched { cancel(id, request: dispatched) } }
                guard let response = try await send("POST", frame: frame, connection: connection, started: { dispatched = $0 }) else {
                    throw Failure("The MCP server sent no reply.")
                }
                defer { response.bytes.task.cancel() }
                var budget = LoopMCP.outputLimit, result: Data?
                try await consume(response, connection: connection, budget: &budget, changed: changed) { data in
                    guard let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          message["method"] == nil, message["id"] as? Int == id else { return false }
                    guard let reply = message["result"] as? [String: Any], message["error"] == nil else {
                        throw Failure("The MCP server rejected the request.")
                    }
                    result = try JSONSerialization.data(withJSONObject: reply)
                    return true
                }
                guard let result else { throw Failure("The MCP server sent no matching reply.") }
                return result
            }
        }

        private func exchange(call: LoopMCP.Request?, catalog: Bool, connection: Connection, id: Int,
                              changed: @escaping @Sendable () -> Void) async throws -> Reply {
            var connection = connection
            var initializing = connection.version == nil
            defer { if initializing { terminate(connection) } }
            var rpc = Exchange(call: call, catalog: catalog)
            rpc.id = id
            var frames: [Data]
            if connection.version == nil {
                frames = [try rpc.initialize()]
            } else { frames = [try rpc.frame("tools/list", [:])] }
            var budget = LoopMCP.outputLimit
            while !frames.isEmpty {
                let frame = frames.removeFirst()
                guard frame.count <= LoopMCP.outputLimit else { throw Failure("The MCP request exceeded the input limit.") }
                let notification = (try JSONSerialization.jsonObject(with: frame) as? [String: Any])?["id"] == nil
                let expected = rpc.id
                var dispatched: URLRequest?
                guard let response = try await send("POST", frame: frame, connection: connection, started: { dispatched = $0 }) else { continue }
                defer { response.bytes.task.cancel() }
                if notification { continue }
                if expected == 1 {
                    if let sessionID = response.headers.value(forHTTPHeaderField: "Mcp-Session-Id") {
                        guard !sessionID.isEmpty, sessionID.utf8.allSatisfy({ (0x21...0x7e).contains($0) }) else {
                            throw Failure("Invalid MCP session identifier.")
                        }
                        connection.id = sessionID
                        connection.cleanup = dispatched
                    }
                }
                try await consume(response, connection: connection, budget: &budget, changed: changed) { data in
                    frames += try rpc.receive(data)
                    if expected == 1, rpc.id != expected {
                        connection.version = rpc.version
                        let message = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                        let hello = message?["result"] as? [String: Any]
                        let capabilities = hello?["capabilities"] as? [String: Any]
                        connection.listChanged = (capabilities?["tools"] as? [String: Any])?["listChanged"] as? Bool == true
                        connection.hasResources = capabilities?["resources"] is [String: Any]
                        connection.instructions = hello?["instructions"] as? String
                    }
                    return rpc.id != expected
                }
                guard rpc.id != expected else { throw Failure("The MCP server sent no matching reply.") }
            }
            guard let result = rpc.result else { throw Failure("The MCP server sent no result.") }
            initializing = false
            return Reply(result: result, connection: connection, nextID: rpc.id)
        }

        private struct Response {
            let bytes: URLSession.AsyncBytes
            let headers: HTTPURLResponse
        }

        /// Read the current grant for every request. Only the exact digest refused on this
        /// request can force a renewal; a newer grant saved by another thread wins instead.
        private func send(_ method: String, frame: Data? = nil, connection: Connection,
                          started: (URLRequest) -> Void = { _ in }) async throws -> Response? {
            if let refusal = KestrelMCPCredentials.insecureHeader(url.absoluteString, names: Array(headers.keys)) {
                throw Failure(refusal, permanent: true)
            }
            var request = URLRequest(url: url, timeoutInterval: timeout)
            request.httpMethod = method
            request.httpBody = frame
            request.allHTTPHeaderFields = headers
            if frame != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
            request.setValue(method == "GET" ? "text/event-stream" : "application/json, text/event-stream", forHTTPHeaderField: "Accept")
            request.setValue(connection.id, forHTTPHeaderField: "Mcp-Session-Id")
            request.setValue(connection.version, forHTTPHeaderField: "MCP-Protocol-Version")
            var credentials: [String: JSONValue] = [:]
            for attempt in 0...1 {
                try Task.checkCancellation()
                if let providerToken {
                    if let refusal = KestrelMCPCredentials.insecure(url.absoluteString) { throw Failure(refusal, permanent: true) }
                    let token = try await providerToken()
                    request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
                } else if let signIn {
                    guard signIn.url == url.absoluteString else { throw needsSignIn }
                    let name = KestrelMCP.namespace(signIn.name)
                    credentials["server"] = .string(name)
                    let response = await KestrelMCPCredentials.answer(.object(credentials), signIns: [name: signIn], piHome: home.directory,
                                                                     renew: MCPOAuth.renewal(piHome: home.directory))
                    if response["error"]?.stringValue == "needs_sign_in" { throw needsSignIn }
                    guard response["error"] == nil else {
                        throw Failure(KestrelMCPCredentials.insecure(url.absoluteString) ?? "Couldn't load the MCP server's sign-in.")
                    }
                    request.setValue(response["authorization"]?.stringValue, forHTTPHeaderField: "Authorization")
                    credentials["rejected"] = response["credential"]
                }
                try Task.checkCancellation()
                started(request)
                let (bytes, reply) = try await session.bytes(for: request)
                guard let response = reply as? HTTPURLResponse else { bytes.task.cancel(); throw Failure("Invalid HTTP reply.") }
                if (200..<300).contains(response.statusCode) { return Response(bytes: bytes, headers: response) }
                bytes.task.cancel()
                if response.statusCode == 401 || response.statusCode == 403 {
                    guard signIn != nil, providerToken == nil else { throw Failure("The MCP server rejected the configured credentials.", permanent: true) }
                    guard attempt == 0 else { throw needsSignIn }
                    credentials["reason"] = .string("unauthorized")
                    credentials["challenge"] = response.value(forHTTPHeaderField: "WWW-Authenticate").map(JSONValue.string)
                    continue
                }
                if method == "GET", response.statusCode == 405 { return nil }
                if response.statusCode == 404, connection.id != nil { throw Expired() }
                throw Failure("MCP server returned HTTP \(response.statusCode).")
            }
            throw needsSignIn
        }

        /// Parse event boundaries incrementally. A CR, LF or CRLF ends a line; an
        /// empty line dispatches all data fields together, ignoring comments and ids.
        struct EventStream {
            private var line = Data(), event = Data()
            private var afterCR = false

            mutating func append(_ byte: UInt8) -> Data? {
                defer { afterCR = byte == 13 }
                if afterCR && byte == 10 { return nil }
                guard byte == 10 || byte == 13 else { line.append(byte); return nil }
                defer { line.removeAll(keepingCapacity: true) }
                if line.isEmpty {
                    defer { event = Data() }
                    return event
                }
                if line.starts(with: "data:".utf8) {
                    let field = line.dropFirst(5)
                    event.append(field.dropFirst(field.first == 32 ? 1 : 0))
                    event.append(10)
                }
                return nil
            }
        }

        /// Server requests on either SSE channel are independent of the outstanding RPC.
        /// Only a matching response completes it; an idle stream has a fresh limit per event.
        private func consume(_ response: Response, connection: Connection, budget: inout Int, idle: Bool = false,
                             changed: @Sendable () -> Void, receive: (Data) throws -> Bool) async throws {
            let bytes = response.bytes
            let streaming = response.headers.mimeType == "text/event-stream"
            try await withTaskCancellationHandler {
                var buffer = Data(), events = EventStream()
                for try await byte in bytes {
                    budget -= 1
                    guard budget >= 0 else { throw Failure("The MCP reply exceeded the output limit.") }
                    guard streaming else { buffer.append(byte); continue }
                    guard let event = events.append(byte) else { continue }
                    if idle { budget = LoopMCP.outputLimit }
                    guard !event.isEmpty else { continue }
                    if let message = try? JSONSerialization.jsonObject(with: event) as? [String: Any], let method = message["method"] as? String {
                        if let id = message["id"] {
                            var reply: [String: Any] = ["jsonrpc": "2.0", "id": id]
                            if method == "ping" { reply["result"] = [String: Any]() }
                            else { reply["error"] = ["code": -32601, "message": "Unsupported method"] }
                            let frame = try JSONSerialization.data(withJSONObject: reply)
                            try await send("POST", frame: frame, connection: connection)?.bytes.task.cancel()
                        } else if method == "notifications/tools/list_changed" { changed() }
                    } else if try receive(event) { return }
                }
                try Task.checkCancellation()
                if !streaming { _ = try receive(buffer) }
            } onCancel: { bytes.task.cancel() }
        }

        func listen(_ connection: Connection, changed: @Sendable () -> Void) async throws -> Bool {
            guard let response = try await send("GET", connection: connection) else { return false }
            defer { response.bytes.task.cancel() }
            guard response.headers.mimeType == "text/event-stream" else { return false }
            var budget = LoopMCP.outputLimit
            try await consume(response, connection: connection, budget: &budget, idle: true, changed: changed) { _ in false }
            return true
        }

        /// Best effort only: never request another credential or refresh a grant during
        /// cancellation. Use the already authorized request, without waiting for a reply.
        private func cleanup(_ request: URLRequest) {
            var request = request
            request.timeoutInterval = 2
            let session = Self.directSession(resourceTimeout: 2)
            session.dataTask(with: request).resume()
            session.finishTasksAndInvalidate()
        }

        private func cancel(_ id: Int, request: URLRequest) {
            var request = request
            guard let notice = try? Exchange().frame("notifications/cancelled", ["requestId": id], notification: true) else { return }
            request.httpBody = notice
            cleanup(request)
        }

        func terminate(_ connection: Connection) {
            guard let id = connection.id, var request = connection.cleanup else { return }
            // Never reuse a revoked grant at shutdown. A rotated token can still end
            // this session, without contacting an authorization server for a new one.
            if let signIn, providerToken == nil, request.value(forHTTPHeaderField: "Authorization") != nil {
                guard let token = KestrelMCPCredentials.Stored.read(signIn, piHome: home.directory)?.token,
                      KestrelMCPCredentials.insecure(url.absoluteString) == nil else { return }
                request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            }
            request.httpBody = nil
            request.httpMethod = "DELETE"
            request.setValue(id, forHTTPHeaderField: "Mcp-Session-Id")
            request.setValue(connection.version, forHTTPHeaderField: "MCP-Protocol-Version")
            cleanup(request)
        }
    }
}
