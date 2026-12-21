import Foundation
import Network

extension MCPOAuth {
    /// A single login's handoff from a remote browser. The authorization code is redeemed only on this host.
    public final class Callback: Sendable {
        private let redirects = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingOldest(1))
        public init() {}
        public func submit(_ redirect: String) { redirects.continuation.yield(redirect) }

        func wait(for expected: URL, state: String, discovery: Discovery) async throws -> String {
            defer { redirects.continuation.finish() }
            for await value in redirects.stream {
                guard let url = URLComponents(string: value.trimmingCharacters(in: .whitespacesAndNewlines)),
                      url.scheme == expected.scheme, url.host == expected.host, url.port == expected.port,
                      url.user == nil, url.password == nil, url.fragment == nil,
                      url.percentEncodedPath == expected.path(percentEncoded: true) else { throw Failure.redirect }
                var query: [String: String] = [:]
                for item in url.queryItems ?? [] {
                    guard query[item.name] == nil else { throw Failure.redirect }
                    query[item.name] = item.value ?? ""
                }
                guard query["state"] == state else { throw Failure.redirect }
                if query["iss"] != nil || discovery.metadata["authorization_response_iss_parameter_supported"] as? Bool == true {
                    guard let issuer = query["iss"], issuer == discovery.metadata["issuer"] as? String else { throw Failure.redirect }
                }
                guard query["error"] == nil else { throw Failure.denied }
                guard let code = query["code"], !code.isEmpty else { throw Failure.redirect }
                return code
            }
            throw CancellationError()
        }

        /// Bind only the literal loopback address, even when the client registered `localhost`.
        func listen(_ redirect: URL, state: String) async throws -> (NWListener, URL) {
            let parameters = NWParameters.tcp
            let host: NWEndpoint.Host = redirect.host == "[::1]" ? "::1" : "127.0.0.1"
            guard let port = UInt16(exactly: redirect.port ?? 0) else { throw Failure.redirect }
            parameters.requiredLocalEndpoint = .hostPort(host: host, port: NWEndpoint.Port(rawValue: port) ?? .any)
            let listener = try NWListener(using: parameters)
            let queue = DispatchQueue(label: "Shepherd.MCPOAuth.callback")
            let ready = AsyncThrowingStream<UInt16, Error>.makeStream()
            listener.stateUpdateHandler = { [weak listener] status in
                switch status {
                case .ready:
                    if let port = listener?.port { ready.continuation.yield(port.rawValue) }
                    ready.continuation.finish()
                case .failed, .waiting, .cancelled: ready.continuation.finish(throwing: Failure.listen)
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + 5) { [weak connection] in connection?.cancel() }
                self?.receive(connection, expected: redirect, state: state, data: Data())
            }
            listener.start(queue: queue)
            do {
                for try await bound in ready.stream {
                    var parts = URLComponents(url: redirect, resolvingAgainstBaseURL: false)
                    parts?.port = Int(bound)
                    guard let url = parts?.url else { throw Failure.listen }
                    return (listener, url)
                }
                throw CancellationError()
            } catch {
                listener.cancel()
                throw error
            }
        }

        private func receive(_ connection: NWConnection, expected: URL, state: String, data: Data) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16384 - data.count) { [weak self] chunk, _, done, error in
                guard let self, let chunk, !chunk.isEmpty, error == nil else { connection.cancel(); return }
                let bytes = data + chunk
                guard bytes.range(of: Data("\r\n\r\n".utf8)) != nil else {
                    if done || bytes.count >= 16384 { connection.cancel(); return }
                    return self.receive(connection, expected: expected, state: state, data: bytes)
                }
                let words = String(decoding: bytes.prefix(while: { $0 != 13 }), as: UTF8.self).split(separator: " ")
                var redirect: String?
                if words.count == 3, words[0] == "GET", words[1].hasPrefix("/"),
                   let target = URLComponents(string: String(words[1])), target.host == nil,
                   target.percentEncodedPath == expected.path(percentEncoded: true), target.fragment == nil,
                   target.queryItems?.first(where: { $0.name == "state" })?.value == state,
                   case .hostPort(_, let port) = connection.currentPath?.localEndpoint {
                    var parts = URLComponents(url: expected, resolvingAgainstBaseURL: false)
                    parts?.port = Int(port.rawValue)
                    parts?.percentEncodedQuery = target.percentEncodedQuery
                    redirect = parts?.string
                }
                let status = redirect == nil ? "400 Bad Request" : "200 OK"
                let text = redirect == nil ? "Invalid sign-in callback." : "Return to Shepherd to finish signing in. You can close this page."
                let response = "HTTP/1.1 \(status)\r\nContent-Type: text/plain\r\nCache-Control: no-store\r\nConnection: close\r\nContent-Length: \(text.utf8.count)\r\n\r\n\(text)"
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
                if let redirect { self.submit(redirect) }
            }
        }
    }
}
