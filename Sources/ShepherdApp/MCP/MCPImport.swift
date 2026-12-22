import ShepherdSessions
import Foundation
import ShepherdProtocol

/// Import… and Paste JSON: servers from a JSON file or pasted text. It reads `mcpServers`
/// (Claude Desktop, Cursor, Claude Code), VS Code's `servers`, a bare `{name: entry}` map, or
/// a fragment without its outer braces (`"linear": {…}`).
enum MCPImport {
    enum Failure: Error, Equatable, CustomStringConvertible {
        case invalid(line: Int)
        case noServers

        var description: String {
            switch self {
            case .invalid(let line): "That isn’t valid JSON (line \(line))."
            case .noServers: "No MCP servers in that JSON: it needs \"mcpServers\", \"servers\", or entries with a command or url."
            }
        }
    }

    static func parse(_ text: String) -> Result<[MCPServerEntry], Failure> {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var parsed = MCPJSON.parse(trimmed)
        if case .failure = parsed, !trimmed.hasPrefix("{") {
            // A fragment copied out of a bigger file.
            let wrapped = MCPJSON.parse("{" + trimmed.trimmingCharacters(in: CharacterSet(charactersIn: ",")) + "}")
            if case .success = wrapped { parsed = wrapped }
        }
        switch parsed {
        case .failure(let error): return .failure(.invalid(line: error.line))
        case .success(let value):
            guard case .object(let root) = value else { return .failure(.noServers) }
            let entries = servers(in: root)
            return entries.isEmpty ? .failure(.noServers) : .success(entries)
        }
    }

    private static func servers(in root: [String: JSONValue]) -> [MCPServerEntry] {
        for key in [MCPConfigDocument.serversKey, MCPConfigDocument.vscodeServersKey] {
            if case .object = root[key] {
                return MCPConfigDocument(root: [MCPConfigDocument.serversKey: root[key]!]).servers
            }
        }
        // A bare map: every value an entry with a command or a url.
        let entries = root.compactMap { name, value -> MCPServerEntry? in
            guard case .object(let json) = value, json["command"] != nil || json["url"] != nil else { return nil }
            return MCPServerEntry(name: name, json: json)
        }
        guard entries.count == root.count else { return [] }
        return entries.sorted { $0.name < $1.name }
    }

    /// A header value's auth scheme ("Bearer ", or "" for none) and what follows it.
    static func splitScheme(_ value: String) -> (scheme: String, secret: String) {
        let parts = value.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, ["bearer", "token", "basic"].contains(parts[0].lowercased()) else { return ("", value) }
        return (String(parts[0]) + " ", String(parts[1].drop { $0 == " " }))
    }

    /// Moves every secret-looking literal (env and header values whose key names a secret) to the
    /// Keychain and leaves a `${keychain:…}` reference in its place. Values that already refer to
    /// a variable stay as they are. `storedAs` names the Keychain item a key's value goes to.
    static func moveSecrets(_ entry: inout MCPServerEntry, to secrets: MCPSecretStore,
                            storedAs: (String) -> String = { $0 }) throws {
        var env = entry.env
        for (key, value) in env where MCPSecretReference.looksSecret(key: key) && !MCPSecretReference.isReference(value) {
            let name = storedAs(key)
            try secrets.set(value, for: MCPSecretReference.account(server: entry.name, name: name))
            env[key] = MCPSecretReference.reference(server: entry.name, name: name)
        }
        if env != entry.env { entry.env = env }
        var headers = entry.headers
        for (key, value) in headers where MCPSecretReference.looksSecret(key: key) && !MCPSecretReference.isReference(value) {
            // `Bearer abc` keeps its scheme in the file: `Bearer ${keychain:server/Authorization}`.
            var (scheme, secret) = splitScheme(value)
            if secret.isEmpty { (scheme, secret) = ("", value) }
            let name = storedAs(key)
            try secrets.set(secret, for: MCPSecretReference.account(server: entry.name, name: name))
            headers[key] = scheme + MCPSecretReference.reference(server: entry.name, name: name)
        }
        if headers != entry.headers { entry.headers = headers }
    }
}
