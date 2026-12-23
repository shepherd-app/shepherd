import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdTestSupport
import Testing

/// A raw browser connection of one agent, as its extension keeps.
final class AgentConnection: @unchecked Sendable {
    let client: ExtensionClient
    let agentID: AgentID
    private var next = 0
    private let diagnostic: (@Sendable (String) -> Void)?

    init(socketPath: String, agent: AgentID, diagnostic: (@Sendable (String) -> Void)? = nil) throws {
        self.diagnostic = diagnostic
        diagnostic?("extension-socket.before")
        client = try ExtensionClient(path: socketPath)
        diagnostic?("extension-socket.after")
        agentID = agent
        diagnostic?("extension-hello.before")
        try client.send(.helloBrowser(agentID: agent))
        diagnostic?("extension-hello.after")
    }

    /// One request, and its reply (the main actor answers it, so the wait is off the actor).
    func ask(_ request: BrowserRequest, as agent: AgentID? = nil) async throws -> ExtensionReply {
        next += 1
        diagnostic?("extension-request.before")
        try client.send(.browser(id: next, agentID: agent ?? agentID, request: request))
        diagnostic?("extension-request.after")
        let client = client
        diagnostic?("extension-result.before")
        let reply = try await Task.detached { try client.readReply(timeout: .seconds(60)) }.value
        diagnostic?("extension-result.after")
        return reply
    }

    func text(_ request: BrowserRequest) async throws -> String {
        guard case .browserResult(_, let text, _) = try await ask(request) else { throw AgentConnectionError("not a result") }
        return text
    }

    func failure(_ request: BrowserRequest) async throws -> (code: String, message: String) {
        guard case .error(_, let code, let message) = try await ask(request) else { throw AgentConnectionError("not a failure") }
        return (code, message)
    }
}

struct AgentConnectionError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// The ref of the first snapshot line containing `needle`.
func browserRef(in snapshot: String, _ needle: String, sourceLocation: SourceLocation = #_sourceLocation) throws -> String {
    let line = try #require(snapshot.split(separator: "\n").first { $0.contains(needle) && $0.contains("[e") },
                            "no ref line for \(needle) in\n\(snapshot)", sourceLocation: sourceLocation)
    let start = try #require(line.range(of: "[e"), sourceLocation: sourceLocation)
    let end = try #require(line[start.upperBound...].firstIndex(of: "]"), sourceLocation: sourceLocation)
    return String(line[line.index(after: start.lowerBound)..<end])
}
