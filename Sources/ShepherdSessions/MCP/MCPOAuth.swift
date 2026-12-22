import CryptoKit
import Foundation
import Network

/// Host-owned MCP sign-ins. Neither an engine nor a browser is started here.
public enum MCPOAuth {
    typealias Object = [String: Any]

    struct Failure: Equatable, LocalizedError {
        let rawValue: String
        private init(_ message: String) { rawValue = message }
        static let endpoint = Failure("MCP sign-in requires HTTPS or a loopback HTTP address. Check the server's OAuth endpoints.")
        static let discovery = Failure("The OAuth metadata doesn't match this MCP server.")
        static let configuration = Failure("Check the MCP server's OAuth client settings and credentials.")
        static let registration = Failure("This MCP server needs a registered OAuth client. Check its client ID and callback URL.")
        static let request = Failure("The MCP server couldn't complete the sign-in request. Try again.")
        static let listen = Failure("Couldn't listen for the MCP sign-in callback. Check the callback port.")
        static let redirect = Failure("The redirect URL doesn't match this sign-in.")
        static let denied = Failure("The MCP sign-in was denied or expired. Sign in again.")
        static let invalidClient = Failure("The MCP server rejected its OAuth client. Sign in again.")
        static let timeout = Failure("MCP sign-in timed out. Try again.")
        static let storage = Failure("Couldn't read or save MCP sign-ins.")
        static let changed = Failure("This sign-in changed while the request was in progress. Try again.")
        var errorDescription: String? { rawValue }

        // Never display userinfo, path, query parameters or untrusted provider response text.
        static func insecure(_ url: URL) -> Failure {
            guard let host = url.host?.lowercased(), host.wholeMatch(of: #/[a-z0-9.\[\]:-]+/#) != nil else { return .endpoint }
            let origin = host + (url.port.map { ":\($0)" } ?? "")
            return Failure("\(origin) uses an insecure http:// address. Sign-in needs https://.")
        }
    }

    struct Settings: Decodable {
        var clientId: String?
        var clientSecret: String?
        var clientName: String?
        var callbackUrl: String?
        var callbackPort: Int?
        var clientRegistration: String?
        var authServerMetadataUrl: String?
        var scope: String?

        static func read(_ signIn: KestrelMCP.SignIn) throws -> Settings {
            guard var settings = try? JSONDecoder().decode(Settings.self, from: Data((signIn.oauth ?? "{}").utf8)),
                  ["auto", "cimd", "dcr"].contains(settings.clientRegistration ?? "auto") else { throw Failure.configuration }
            if let raw = settings.clientSecret {
                // Only references explicitly supplied to the sign-in may read Shepherd's own secrets.
                var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("SHEPHERD_") }
                environment.merge(signIn.environment) { _, value in value }
                let value = KestrelMCP.expanded(raw, from: environment)
                guard !raw.hasPrefix("!"), !value.isEmpty, !value.contains("${"), settings.clientId != nil else { throw Failure.configuration }
                settings.clientSecret = value
            }
            return settings
        }

        func callbackURL() throws -> URL {
            guard var parts = URLComponents(string: callbackUrl ?? "http://127.0.0.1/callback"), parts.scheme == "http",
                  ["localhost", "127.0.0.1", "[::1]"].contains(parts.host), parts.query == nil, parts.fragment == nil,
                  parts.user == nil, parts.password == nil, callbackPort == nil || parts.port == nil || callbackPort == parts.port
            else { throw Failure.configuration }
            if parts.path.isEmpty { parts.path = "/" }
            if let port = parts.port ?? callbackPort {
                guard (1024...65535).contains(port) else { throw Failure.configuration }
                parts.port = port
            }
            guard let url = parts.url else { throw Failure.configuration }
            return url
        }

        var configuredClient: Object? {
            guard let clientId else { return nil }
            var client: Object = ["client_id": clientId]
            client["client_secret"] = clientSecret
            return client
        }

        /// Compatible with the pi client IDs used by existing sign-ins. Without RFC 9207 each server has a
        /// distinct callback path and document. No document is fetched by Shepherd.
        func document(_ discovery: Discovery, server: URL) throws -> (id: String, suffix: String)? {
            guard clientId == nil, clientRegistration != "dcr", clientRegistration == "cimd" || clientName == nil,
                  discovery.metadata["client_id_metadata_document_supported"] as? Bool == true,
                  (discovery.metadata["token_endpoint_auth_methods_supported"] as? [String])?.contains("none") == true,
                  try callbackURL().path == "/callback", try callbackURL().host != "[::1]" else {
                if clientRegistration == "cimd" { throw Failure.registration }
                return nil
            }
            let id = base64(Data(SHA256.hash(data: Data(server.absoluteString.utf8)).prefix(9)))
            let suffix = discovery.metadata["authorization_response_iss_parameter_supported"] as? Bool == true ? "" : "/" + id
            return ("https://pi.dev/oauth\(suffix)/client.json", suffix)
        }
    }

    public static func login(_ signIn: KestrelMCP.SignIn, piHome: URL, timeout: TimeInterval = 300,
                             callback: Callback = Callback(), onURL: @escaping @Sendable (URL) -> Void) async throws {
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    try await Task.sleep(for: .seconds(timeout))
                    throw Failure.timeout
                }
                group.addTask { try await authorize(signIn, piHome: piHome, callback: callback, onURL: onURL) }
                defer { group.cancelAll() }
                try await group.next()
            }
        } catch {
            try Task.checkCancellation()
            throw error as? Failure ?? Failure.request
        }
    }

    public static func logout(_ signIn: KestrelMCP.SignIn, piHome: URL) throws {
        let store = Store(signIn, piHome: piHome)
        guard FileManager.default.fileExists(atPath: store.file.path) else { return }
        do { try store.save(nil) } catch { throw Failure.storage }
    }

    private static func base64(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func nonce() -> String { SymmetricKey(size: .bits256).withUnsafeBytes { base64(Data($0)) } }

    private static func authorize(_ signIn: KestrelMCP.SignIn, piHome: URL, callback: Callback,
                                  onURL: @escaping @Sendable (URL) -> Void) async throws {
        try Task.checkCancellation()
        let server = try HTTP.endpoint(KestrelMCPCredentials.Stored.normalized(signIn.url))
        let store = Store(signIn, piHome: piHome)
        let settings = try Settings.read(signIn)
        var previous = try store.load()
        if let tokens = previous["tokens"] as? Object, let access = tokens["access_token"] as? String, tokens["refresh_token"] != nil {
            let result = await renewal(piHome: piHome)(signIn, "refresh", KestrelMCPCredentials.credential(access), nil)
            if case .token = result { return }
            try Task.checkCancellation()
            previous = try store.load()
        }
        let discovery = try await Discovery.discover(server, settings: settings, cached: nil, challenge: nil)
        if let methods = discovery.metadata["code_challenge_methods_supported"] as? [String], !methods.contains("S256") { throw Failure.discovery }
        if let types = discovery.metadata["response_types_supported"] as? [String], !types.contains("code") { throw Failure.discovery }
        let scope = settings.scope ?? discovery.scopes
        let registered = previous["clientInformation"] as? Object
        let registeredURLs = registered?["redirect_uris"] as? [String] ?? []
        let document = try settings.document(discovery, server: server)
        var preferred = try settings.callbackURL()
        if let document, !document.suffix.isEmpty { preferred.appendPathComponent(String(document.suffix.dropFirst())) }
        let state = nonce()
        let listener: NWListener, redirect: URL
        if preferred.port == nil, let old = registeredURLs.first, let port = URL(string: old)?.port, port >= 1024,
           var parts = URLComponents(url: preferred, resolvingAgainstBaseURL: false), document == nil {
            parts.port = port
            if let url = parts.url, registeredURLs.contains(url.absoluteString), let bound = try? await callback.listen(url, state: state) {
                (listener, redirect) = bound
            } else {
                (listener, redirect) = try await callback.listen(preferred, state: state)
            }
        } else {
            (listener, redirect) = try await callback.listen(preferred, state: state)
        }
        defer { listener.cancel() }
        let client: Object
        var next: Object = [:]
        if let configured = settings.configuredClient {
            client = configured
        } else if let document {
            client = ["client_id": document.id]
        } else if let registered, registeredURLs.contains(redirect.absoluteString),
                  (previous["discovery"] as? Object)?["authorizationServerUrl"] as? String == discovery.issuer.absoluteString {
            client = registered
            next["clientInformation"] = client
        } else {
            guard discovery.metadata.isEmpty || discovery.metadata["registration_endpoint"] != nil else { throw Failure.registration }
            var registration: Object = ["client_name": settings.clientName ?? "Shepherd", "redirect_uris": [redirect.absoluteString],
                                        "grant_types": ["authorization_code", "refresh_token"], "response_types": ["code"],
                                        "token_endpoint_auth_method": "none"]
            registration["scope"] = scope
            guard let registered = try await HTTP.request(discovery.endpoint("register"), body: JSONSerialization.data(withJSONObject: registration))
            else { throw Failure.registration }
            client = registered
            next["clientInformation"] = client
        }
        guard let id = client["client_id"] as? String, !id.isEmpty,
              var parts = URLComponents(url: try discovery.endpoint("authorize"), resolvingAgainstBaseURL: false) else { throw Failure.registration }
        let verifier = nonce()
        var fields = ["response_type": "code", "state": state, "client_id": id, "redirect_uri": redirect.absoluteString,
                      "code_challenge_method": "S256", "code_challenge": base64(Data(SHA256.hash(data: Data(verifier.utf8))))]
        fields["resource"] = discovery.resource
        fields["scope"] = scope
        if scope?.split(separator: " ").contains("offline_access") == true { fields["prompt"] = "consent" }
        parts.queryItems = parts.queryItems?.filter { fields[$0.name] == nil }
        parts.percentEncodedQuery = [parts.percentEncodedQuery, form(fields)].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "&")
        guard let url = parts.url else { throw Failure.endpoint }
        try Task.checkCancellation()
        onURL(url)
        let code = try await callback.wait(for: redirect, state: state, discovery: discovery)
        var tokens = try await discovery.tokens(client: client, grant: ["grant_type": "authorization_code", "code": code,
                                                                       "redirect_uri": redirect.absoluteString, "code_verifier": verifier])
        if tokens["scope"] == nil { tokens["scope"] = scope }
        try Task.checkCancellation()
        _ = try save(tokens, state: next, previous: previous, server: server, discovery: discovery, store: store)
    }

    public static func renewal(piHome: URL) -> KestrelMCPCredentials.Renew {
        { signIn, mode, rejected, challenge in
            if challenge.map(KestrelMCPCredentials.asksForScope) == true { return .needsSignIn }
            let store = Store(signIn, piHome: piHome)
            guard FileManager.default.fileExists(atPath: store.file.path) else { return .needsSignIn }
            do {
                let server = try HTTP.endpoint(KestrelMCPCredentials.Stored.normalized(signIn.url))
                return try await store.withRefreshLock {
                    let previous = try store.load()
                    guard let tokens = previous["tokens"] as? Object, let token = tokens["access_token"] as? String, !token.isEmpty else { return .needsSignIn }
                    let expires = previous["tokensExpireAt"] as? Double
                    let refused = mode == "refresh" && rejected == KestrelMCPCredentials.credential(token)
                    let expiring = expires.map { $0 - KestrelMCPCredentials.skew <= Date().timeIntervalSince1970 * 1000 } ?? false
                    if !refused && !expiring { return .token(token, expiresAt: expires) }
                    guard let refresh = tokens["refresh_token"] as? String, !refresh.isEmpty else { return .needsSignIn }
                    let settings = try Settings.read(signIn)
                    let discovery = try await Discovery.discover(server, settings: settings, cached: previous["discovery"] as? Object, challenge: challenge)
                    var client = settings.configuredClient ?? previous["clientInformation"] as? Object
                    if client == nil, let document = try settings.document(discovery, server: server) { client = ["client_id": document.id] }
                    guard let client else { return .needsSignIn }
                    var renewed: Object
                    do {
                        renewed = try await discovery.tokens(client: client, grant: ["grant_type": "refresh_token", "refresh_token": refresh])
                    } catch let failure as Failure where failure == .denied || failure == .invalidClient {
                        // Invalid grants should stop showing as signed in. Preserve an in-progress browser
                        // authorization, and never erase another login or a token rotated by a peer.
                        var invalidated = previous
                        invalidated["tokens"] = nil
                        invalidated["tokensExpireAt"] = nil
                        if failure == .invalidClient {
                            invalidated["clientInformation"] = nil
                            invalidated["discovery"] = nil
                        }
                        try store.save(invalidated, replacing: previous)
                        return .needsSignIn
                    }
                    if renewed["refresh_token"] == nil { renewed["refresh_token"] = refresh }
                    if renewed["scope"] == nil { renewed["scope"] = tokens["scope"] }
                    return try save(renewed, state: previous, previous: previous, server: server, discovery: discovery, store: store)
                }
            } catch let failure as Failure where failure == .denied { return .needsSignIn }
            catch { return .failed((error as? Failure)?.rawValue ?? "Renewing the sign-in failed.") }
        }
    }

    private static func save(_ tokens: Object, state: Object, previous: Object, server: URL, discovery: Discovery,
                             store: Store) throws -> KestrelMCPCredentials.Renewed {
        guard let token = tokens["access_token"] as? String else { throw Failure.request }
        var next = state
        next["tokens"] = tokens
        next["serverUrl"] = server.absoluteString
        next["discovery"] = discovery.state
        let expiry = (tokens["expires_in"] as? Double).map { floor((Date().timeIntervalSince1970 + $0) * 1000) }
        next["tokensExpireAt"] = expiry
        try store.save(next, replacing: previous)
        return .token(token, expiresAt: expiry)
    }
}
