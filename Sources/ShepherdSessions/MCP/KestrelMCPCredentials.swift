import CryptoKit
import Foundation
import ShepherdCore
import ShepherdProtocol

/// The host's side of a Kestrel thread's remote MCP sign-ins (Kestrel's `mcp_credential_request`, `HostSignIns`): pi's
/// MCP keeps a server's OAuth sign-in in pi's home (`mcp-auth.json`), which Settings ▸ Tools ▸ MCP servers signs in to and
/// reads, and a Kestrel thread is signed in from the same sign-in, renewed the way pi renews it, so pi threads, Kestrel
/// threads and Settings always see one sign-in.
///
/// What pi's auth provider decides without the network is decided here from the store, read only: no sign-in sends no
/// `Authorization`; a token is given as it is unless it expires within 30 seconds; a token the server refused is renewed,
/// unless the store holds a newer one or no refresh token, or the server asked for more scope (only a new sign-in helps).
/// `MCPOAuth` renews under the same per-server lock as pi, with or without an engine installed.
/// A token is answered over the thread's own channel, never put in an
/// argument, a log or another file; Kestrel names the one it was given by `credential`, a digest of it.
public enum KestrelMCPCredentials {
    /// What a renewal says: the token pi's provider now holds, or why there is none.
    public enum Renewed: Equatable, Sendable {
        case token(String, expiresAt: Double?)
        case needsSignIn
        case failed(String)
    }

    /// Renews `signIn`'s token as pi's provider does: `refresh` after the server refused the token named `rejected`, else
    /// `token` (renewed when it expires within 30 seconds).
    public typealias Renew = @Sendable (_ signIn: KestrelMCP.SignIn, _ mode: String, _ rejected: String?, _ challenge: String?) async -> Renewed

    /// The remote servers the host signs each Kestrel thread in to, from the thread's latest launch (`KestrelMCP.signIns`),
    /// for its channel's answers. Any thread.
    public final class Registry: @unchecked Sendable {
        private let lock = NSLock()
        private var byAgent: [AgentID: [String: KestrelMCP.SignIn]] = [:]

        public init() {}

        public func set(_ signIns: [String: KestrelMCP.SignIn], for agent: AgentID) {
            lock.withLock { byAgent[agent] = signIns.isEmpty ? nil : signIns }
        }

        public func signIns(for agent: AgentID) -> [String: KestrelMCP.SignIn] {
            lock.withLock { byAgent[agent] ?? [:] }
        }
    }

    /// pi's own words when a server needs a sign-in (`signInRequiredMessage`).
    static func signInMessage(_ name: String) -> String { "MCP server \"\(name)\" requires sign-in. Run /mcp to sign in." }

    /// How long before its expiry pi renews a token.
    static let skew: Double = 30_000

    /// The fields of the `mcp_credential_response` that answers `request`.
    public static func answer(_ request: JSONValue, signIns: [String: KestrelMCP.SignIn], piHome: URL, now: Date = Date(),
                              renew: Renew) async -> [String: JSONValue] {
        let server = request["server"]?.stringValue ?? ""
        guard let signIn = signIns[server] else {
            return ["error": .string("failed"), "message": .string("Shepherd doesn't sign this thread in to \(server).")]
        }
        let reason = request["reason"]?.stringValue ?? "start"
        let rejected = request["rejected"]?.stringValue
        let challenge = request["challenge"]?.stringValue
        let needsSignIn: [String: JSONValue] = ["error": .string("needs_sign_in"), "message": .string(signInMessage(signIn.name))]

        func give(_ renewed: Renewed) -> [String: JSONValue] {
            switch renewed {
            case .needsSignIn: return needsSignIn
            case .failed(let message): return ["error": .string("failed"), "message": .string(message)]
            case .token(let token, let expiresAt):
                // pi sends a token over https, or to this Mac, only.
                if let refusal = insecure(signIn.url) { return ["error": .string("failed"), "message": .string(refusal)] }
                var fields: [String: JSONValue] = ["authorization": .string("Bearer " + token), "credential": .string(credential(token))]
                if let expiresAt { fields["expiresAt"] = .number(expiresAt) }
                return fields
            }
        }
        // pi's `token()`: the stored token, renewed first when it is about to expire and can be.
        func current(_ stored: Stored) async -> [String: JSONValue] {
            guard let token = stored.token else { return [:] }
            let expiring = stored.expiresAt.map { $0 - skew <= now.timeIntervalSince1970 * 1000 } ?? false
            guard expiring, stored.refreshable else { return give(.token(token, expiresAt: stored.expiresAt)) }
            return give(await renew(signIn, "token", nil, nil))
        }

        guard let stored = Stored.read(signIn, piHome: piHome) else {
            // Read again under the renewal lock.
            return give(await renew(signIn, reason == "unauthorized" ? "refresh" : "token", rejected, challenge))
        }
        switch reason {
        case "unauthorized":
            // A refresh keeps the scope granted, so more scope needs a new sign-in.
            if challenge.map(asksForScope) == true { return needsSignIn }
            guard let token = stored.token else { return needsSignIn }
            // Renewed or signed in since the refused one was given: that one is used.
            if credential(token) != rejected { return await current(stored) }
            guard stored.refreshable else { return needsSignIn }
            return give(await renew(signIn, "refresh", rejected, challenge))
        case "check":
            // A server that needed a sign-in: only a token other than the refused one is a sign-in made since.
            guard let token = stored.token, credential(token) != rejected else { return needsSignIn }
            return await current(stored)
        default:
            return await current(stored)
        }
    }

    /// A token's name on the wire: the start of its SHA-256 (as the renewal script computes it).
    static func credential(_ token: String) -> String {
        String(SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined().prefix(32))
    }

    /// Whether a bearer challenge asks for more scope (step-up authorization).
    static func asksForScope(_ challenge: String) -> Bool {
        challenge.range(of: #"(^|[\s,])error="?insufficient_scope"?"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// pi's refusal to send a token to a plain http address other than this Mac's (Shepherd's engine patch), or nil.
    static func insecure(_ address: String) -> String? {
        guard let url = URL(string: address), let scheme = url.scheme?.lowercased(), scheme != "https" else { return nil }
        let host = url.host?.lowercased() ?? ""
        var ipv4 = in_addr()
        let local = inet_pton(AF_INET, host, &ipv4) == 1 && UInt32(bigEndian: ipv4.s_addr) >> 24 == 127
        if host == "localhost" || host == "::1" || host == "[::1]" || local { return nil }
        let named = url.port.map { "\(host):\($0)" } ?? (host.isEmpty ? address : host)
        return "\(named) uses an insecure \(scheme):// address. Sign-in needs https://. Change the server's address to https://, or sign out of it."
    }

    static func insecureHeader(_ address: String, names: [String]) -> String? {
        guard let refusal = insecure(address) else { return nil }
        for name in names.sorted() {
            let key = name.lowercased()
            if key == "cookie" || ["token", "key", "secret", "auth"].contains(where: { key.contains($0) }) {
                return refusal.replacingOccurrences(of: "sign out of it.", with: "remove its \(name) header.")
            }
        }
        return nil
    }

    // MARK: The store

    /// What pi's store holds for a server: its token, whether it can be refreshed, and when it expires (ms).
    struct Stored: Equatable {
        static func keys(_ signIn: KestrelMCP.SignIn, piHome: URL) -> [String] {
            let store = MCPOAuth.Store(signIn, piHome: piHome)
            return store.key == store.legacy ? [store.key] : [store.key, store.legacy]
        }

        var token: String?
        var refreshable = false
        var expiresAt: Double?

        /// The server's state in `<piHome>/mcp-auth.json` under pi's keys (`McpOAuthCredentialStore`): `mcp__<name>|<url>`,
        /// `mcp__<name>@<space>|<url>` for a space's own server, or the key before it (the URL alone, or unscoped). Nil when
        /// the file can't be read as JSON; empty when it holds nothing for the server.
        static func read(_ signIn: KestrelMCP.SignIn, piHome: URL) -> Stored? {
            let file = piHome.appendingPathComponent("mcp-auth.json")
            guard let data = try? Data(contentsOf: file) else {
                return FileManager.default.fileExists(atPath: file.path) ? nil : Stored()
            }
            if data.allSatisfy({ $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }) { return Stored() }
            guard let states = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            let keys = MCPOAuth.Store(signIn, piHome: piHome)
            guard let state = try? keys.state(in: states) else { return nil }
            let tokens = state["tokens"] as? [String: Any]
            let token = (tokens?["access_token"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            return Stored(token: token, refreshable: (tokens?["refresh_token"] as? String).map { !$0.isEmpty } ?? false,
                          expiresAt: (state["tokensExpireAt"] as? NSNumber)?.doubleValue)
        }

        /// Whether pi's `mcp.json` (Settings' servers) names the server: its sign-in is then shared by every space.
        static func inGlobalConfig(_ name: String, piHome: URL) -> Bool {
            guard let data = try? Data(contentsOf: piHome.appendingPathComponent("mcp.json")),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
            return (root[MCPConfigDocument.serversKey] as? [String: Any])?[name] != nil
        }

        /// An address as JavaScript's `URL` writes it: scheme and host in lower case, a default port dropped, and `/` for
        /// an empty path.
        static func normalized(_ address: String) -> String {
            guard var parts = URLComponents(string: address), let scheme = parts.scheme?.lowercased(), parts.host != nil else { return address }
            parts.scheme = scheme
            parts.host = parts.host?.lowercased()
            if (scheme == "https" && parts.port == 443) || (scheme == "http" && parts.port == 80) { parts.port = nil }
            if parts.path.isEmpty { parts.path = "/" }
            return parts.string ?? address
        }
    }

    // MARK: Renewing

    public static func renewal(_ pi: PiSetup) -> Renew {
        MCPOAuth.renewal(piHome: pi.home)
    }
}
