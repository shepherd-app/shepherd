import Foundation
import CryptoKit
import ShepherdCore

private struct MCPSetupAnyCodingKey: CodingKey {
    var stringValue: String
    var intValue: Int?
    init?(stringValue: String) { self.stringValue = stringValue; intValue = nil }
    init?(intValue: Int) { self.stringValue = String(intValue); self.intValue = intValue }
}

/// The complete input an agent may propose to Shepherd's existing Add MCP server flow.
/// Credentials, environment values, headers, config paths, and raw config are intentionally absent.
public struct MCPSetupDraft: Codable, Hashable, Sendable {
    public enum Destination: String, Codable, Hashable, Sendable {
        case global
        case owningSpace = "owning_space"
    }

    public var name: String
    public var destination: Destination
    public var url: String?
    public var command: String?
    public var args: [String]

    private enum CodingKeys: String, CodingKey { case name, destination, url, command, args }

    public init(name: String, destination: Destination, url: String? = nil, command: String? = nil, args: [String] = []) {
        self.name = name
        self.destination = destination
        self.url = url
        self.command = command
        self.args = args
    }

    public init(from decoder: Decoder) throws {
        let allFields = try decoder.container(keyedBy: MCPSetupAnyCodingKey.self)
        let allowed = Set(["name", "destination", "url", "command", "args"])
        if let extra = allFields.allKeys.first(where: { !allowed.contains($0.stringValue) }) {
            throw DecodingError.dataCorruptedError(forKey: extra, in: allFields,
                                                   debugDescription: "MCP setup drafts accept only name, destination, URL or command and arguments.")
        }
        let values = try decoder.container(keyedBy: CodingKeys.self)
        name = try values.decode(String.self, forKey: .name)
        destination = try values.decode(Destination.self, forKey: .destination)
        url = try values.decodeIfPresent(String.self, forKey: .url)
        command = try values.decodeIfPresent(String.self, forKey: .command)
        args = try values.decodeIfPresent([String].self, forKey: .args) ?? []
    }
}

/// Scope resolved by the host from the requesting thread. The wire never accepts a space ID or path from the agent.
public struct MCPSetupScope: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable {
        case global
        case space
    }

    public var kind: Kind
    public var spaceID: SpaceID?
    public var name: String?

    public init(kind: Kind, spaceID: SpaceID? = nil, name: String? = nil) {
        self.kind = kind
        self.spaceID = spaceID
        self.name = name
    }

    public static let global = MCPSetupScope(kind: .global)

    public static func space(_ id: SpaceID, name: String) -> MCPSetupScope {
        MCPSetupScope(kind: .space, spaceID: id, name: name)
    }

    public var label: String {
        switch kind {
        case .global: "Global MCP servers · This Mac"
        case .space: "Space · \(name ?? "Unknown") · This Mac"
        }
    }
}

/// A time limited request shown to the local app. `scope` and `agentID` are host-resolved.
public struct MCPSetupProposal: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var agentID: AgentID
    /// Owner resolved from the live thread even when the requested destination is global.
    public var ownerSpaceID: SpaceID?
    /// Live engine session at proposal time, when the thread already has one.
    public var sessionID: SessionID?
    public var scope: MCPSetupScope
    public var draft: MCPSetupDraft
    public var expiresAt: Double

    public init(id: UUID = UUID(), agentID: AgentID, ownerSpaceID: SpaceID? = nil, sessionID: SessionID? = nil,
                scope: MCPSetupScope, draft: MCPSetupDraft, expiresAt: Double) {
        self.id = id
        self.agentID = agentID
        self.ownerSpaceID = ownerSpaceID
        self.sessionID = sessionID
        self.scope = scope
        self.draft = draft
        self.expiresAt = expiresAt
    }
}

/// Sanitized proof that the app saved one user-reviewed settings entry. It contains no server
/// definition or credentials, only the name and a one-way signature for the host to recheck.
public struct MCPSetupConfigReceipt: Codable, Hashable, Sendable {
    public var name: String
    public var signature: String

    public init(name: String, signature: String) {
        self.name = name
        self.signature = signature
    }
}

/// A one-way receipt for the exact settings entry the person saved. The digest is carried only
/// between Shepherd's app and its host; it never appears in an agent-facing tool result.
public enum MCPSetupConfigSignature {
    private struct Payload: Encodable {
        var proposalID: UUID
        var scope: MCPSetupScope
        var name: String
        var entry: [String: JSONValue]
    }

    public static func make(proposalID: UUID, scope: MCPSetupScope, name: String, entry: [String: JSONValue]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = (try? encoder.encode(Payload(proposalID: proposalID, scope: scope, name: name, entry: entry))) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// What the user-facing add flow actually completed. `ready` is reserved for a later live-refresh verification.
public enum MCPSetupOutcome: String, Codable, Hashable, Sendable {
    case dismissed
    case cancelled
    case saved
    case needsSignIn
    case refreshPending
    case ready
    case timedOut
}
