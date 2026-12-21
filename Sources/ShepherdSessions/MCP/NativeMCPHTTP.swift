import Foundation
import ShepherdProtocol

extension NativeMCP {
    /// A configured server gets its own ephemeral session. Never forward a configured header,
    /// session id or bearer token to a redirect target.
    private final class DirectOnly: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static func http(_ url: URL, headers: [String: String], signIn: KestrelMCP.SignIn?, home: PiHome,
                     call: LoopMCP.Request?, timeout: TimeInterval) async throws -> Data {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: configuration, delegate: DirectOnly(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let deadline = Date().addingTimeInterval(timeout)
        var exchange = Exchange(call: call)
        var frames = [try exchange.initialize()]
        var sessionID: String?
        var budget = LoopMCP.outputLimit
        let pi = PiSetup(engine: home.engine, home: home.directory, userHome: home.userHome)
        while !frames.isEmpty {
            let frame = frames.removeFirst()
            let notification = !(try JSONSerialization.jsonObject(with: frame) as? [String: Any] ?? [:]).keys.contains("id")
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.httpBody = frame
            request.allHTTPHeaderFields = headers
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id")
            if exchange.id > 1 { request.setValue(exchange.version, forHTTPHeaderField: "MCP-Protocol-Version") }
            var credentials: [String: JSONValue] = [:]
            for attempt in 0...1 {
                try Task.checkCancellation()
                if let signIn {
                    let name = KestrelMCP.namespace(signIn.name)
                    credentials["server"] = .string(name)
                    let response = await KestrelMCPCredentials.answer(.object(credentials), signIns: [name: signIn], piHome: home.directory,
                                                                     renew: KestrelMCPCredentials.renewal(pi))
                    if response["error"]?.stringValue == "needs_sign_in" { throw needsSignIn }
                    guard response["error"] == nil else { throw Failure("Couldn't load the MCP server's sign-in.") }
                    request.setValue(response["authorization"]?.stringValue, forHTTPHeaderField: "Authorization")
                    credentials["rejected"] = response["credential"]
                }
                request.timeoutInterval = deadline.timeIntervalSinceNow
                guard request.timeoutInterval > 0 else { throw timedOut }
                let (bytes, response) = try await session.bytes(for: request)
                defer { bytes.task.cancel() }
                guard let response = response as? HTTPURLResponse else { throw Failure("Invalid HTTP reply.") }
                if response.statusCode == 401 || response.statusCode == 403 {
                    guard signIn != nil else { throw Failure("The MCP server rejected the configured credentials.", permanent: true) }
                    guard attempt == 0 else { throw needsSignIn }
                    credentials["reason"] = .string("unauthorized")
                    credentials["challenge"] = response.value(forHTTPHeaderField: "WWW-Authenticate").map(JSONValue.string)
                    continue
                }
                guard (200..<300).contains(response.statusCode) else { throw Failure("MCP server returned HTTP \(response.statusCode).") }
                if notification { break }
                if exchange.id == 1 { sessionID = response.value(forHTTPHeaderField: "Mcp-Session-Id") }
                let streaming = response.mimeType == "text/event-stream"
                let before = exchange.id
                var buffer = Data(), event = Data()
                for try await byte in bytes {
                    budget -= 1
                    guard budget >= 0 else { throw Failure("The MCP reply exceeded the output limit.") }
                    if streaming && byte == 10 {
                        if buffer.last == 13 { buffer.removeLast() }
                        if buffer.isEmpty && !event.isEmpty {
                            frames += try exchange.receive(event)
                            if exchange.id != before { break }
                            event.removeAll(keepingCapacity: true)
                        } else if buffer.starts(with: "data:".utf8) {
                            event.append(buffer.dropFirst(5)); event.append(10)
                        }
                        buffer.removeAll(keepingCapacity: true)
                    } else { buffer.append(byte) }
                }
                if !streaming { frames += try exchange.receive(buffer) }
                guard exchange.id != before else { throw Failure("The MCP server sent no matching reply.") }
                break
            }
        }
        guard let result = exchange.result else { throw Failure("The MCP server sent no result.") }
        return result
    }
}
