import Foundation

extension MCPOAuth {
    /// Never follow redirects with a refresh token, verifier or client credential, or use browser/session cookies.
    /// A configured server's own session takes this delegate too (`NativeMCP.HTTP`).
    final class HTTP: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }

        static func endpoint(_ string: String?) throws -> URL {
            guard let string, let url = URL(string: string), let host = url.host, !host.isEmpty,
                  url.user == nil, url.password == nil, url.fragment == nil,
                  ["https", "http"].contains(url.scheme?.lowercased())
            else { throw Failure.endpoint }
            if KestrelMCPCredentials.insecure(string) != nil { throw Failure.insecure(url) }
            return url
        }

        static func request(_ url: URL, body: Data? = nil, basic: String? = nil, form: Bool = false) async throws -> Object? {
            var request = URLRequest(url: url, timeoutInterval: 15)
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            if let body {
                request.httpMethod = "POST"
                request.httpBody = body
                request.setValue(form ? "application/x-www-form-urlencoded" : "application/json", forHTTPHeaderField: "Content-Type")
            }
            if let basic { request.setValue("Basic " + basic, forHTTPHeaderField: "Authorization") }
            let configuration = NativeMCP.ephemeralConfiguration()
            configuration.timeoutIntervalForResource = 15
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            let (bytes, response) = try await session.bytes(for: request, delegate: HTTP())
            guard let status = (response as? HTTPURLResponse)?.statusCode else { throw Failure.request }
            if body == nil, (400..<500).contains(status) || status == 502 { return nil }
            var data = Data()
            for try await byte in bytes {
                guard data.count < 1 << 20 else { throw Failure.request }
                data.append(byte)
            }
            guard let object = try JSONSerialization.jsonObject(with: data) as? Object else { throw Failure.request }
            guard (200..<300).contains(status) else {
                if form, [400, 401].contains(status), let error = object["error"] as? String {
                    if error == "invalid_grant" { throw Failure.denied }
                    if error == "invalid_client" || error == "unauthorized_client" { throw Failure.invalidClient }
                }
                throw Failure.request
            }
            return object
        }
    }

    struct Discovery {
        let issuer: URL
        let metadata: Object
        let resource: String?
        let scopes: String?
        let state: Object

        static func discover(_ server: URL, settings: Settings, cached: Object?, challenge: String?) async throws -> Discovery {
            var state = cached ?? [:]
            var resourceInfo = state["resourceMetadata"] as? Object
            var metadata = state["authorizationServerMetadata"] as? Object
            var issuer = state["authorizationServerUrl"] as? String
            if issuer == nil {
                if let challenge, let match = challenge.firstMatch(of: #/\bresource_metadata="([^"]+)"/#) {
                    let url = try HTTP.endpoint(String(match.1))
                    // The challenge comes over an engine's channel. It cannot redirect a legacy
                    // refresh token to an issuer of its choosing via an unrelated metadata URL.
                    guard server.scheme == url.scheme, server.host?.lowercased() == url.host?.lowercased(),
                          server.port == url.port else { throw Failure.discovery }
                    resourceInfo = try await HTTP.request(url)
                    state["resourceMetadataUrl"] = url.absoluteString
                } else {
                    resourceInfo = try await wellKnown(server, name: "oauth-protected-resource")
                }
                if let configured = settings.authServerMetadataUrl {
                    metadata = try await HTTP.request(HTTP.endpoint(configured))
                    guard let expected = metadata?["issuer"] as? String else { throw Failure.discovery }
                    issuer = expected
                } else {
                    issuer = (resourceInfo?["authorization_servers"] as? [String])?.first ?? URL(string: "/", relativeTo: server)?.absoluteURL.absoluteString
                }
            }
            let authority = try HTTP.endpoint(issuer)
            guard authority.query == nil else { throw Failure.discovery }
            var resource: String?
            if let resourceInfo {
                let url = try HTTP.endpoint(resourceInfo["resource"] as? String)
                guard server.scheme == url.scheme, server.host?.lowercased() == url.host?.lowercased(), server.port == url.port,
                      (server.path + "/").hasPrefix(url.path == "/" ? "/" : url.path + "/") else { throw Failure.discovery }
                resource = url.absoluteString
            }
            if metadata == nil { metadata = try await wellKnown(authority, name: "oauth-authorization-server") }
            if let metadata {
                guard let advertised = metadata["issuer"] as? String,
                      advertised.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == issuer?.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                else { throw Failure.discovery }
                for name in ["token_endpoint", "authorization_endpoint", "registration_endpoint"] where metadata[name] != nil {
                    _ = try HTTP.endpoint(metadata[name] as? String)
                }
                guard metadata["token_endpoint"] != nil else { throw Failure.discovery }
            }
            state["authorizationServerUrl"] = issuer
            state["authorizationServerMetadata"] = metadata
            state["resourceMetadata"] = resourceInfo
            return Discovery(issuer: authority, metadata: metadata ?? [:], resource: resource,
                             scopes: (resourceInfo?["scopes_supported"] as? [String])?.joined(separator: " "), state: state)
        }

        /// RFC 9728 path then root; RFC 8414 followed by the two OpenID discovery locations.
        static func wellKnown(_ base: URL, name: String) async throws -> Object? {
            guard var parts = URLComponents(url: base, resolvingAgainstBaseURL: false) else { throw Failure.discovery }
            let path = parts.percentEncodedPath == "/" ? "" : parts.percentEncodedPath
            parts.query = nil
            var paths = ["/.well-known/" + name + path]
            if name == "oauth-protected-resource" {
                if !path.isEmpty { paths.append("/.well-known/" + name) }
            } else {
                paths.append("/.well-known/openid-configuration" + path)
                if !path.isEmpty { paths.append(path + "/.well-known/openid-configuration") }
            }
            for candidate in paths {
                parts.percentEncodedPath = candidate
                guard let url = parts.url else { throw Failure.discovery }
                if let object = try await HTTP.request(url) { return object }
            }
            return nil
        }

        func endpoint(_ name: String) throws -> URL {
            if metadata.isEmpty { return try HTTP.endpoint(URL(string: "/" + name, relativeTo: issuer)?.absoluteURL.absoluteString) }
            let field = name == "authorize" ? "authorization" : name == "register" ? "registration" : name
            return try HTTP.endpoint(metadata[field + "_endpoint"] as? String)
        }

        func tokens(client: Object, grant: [String: String]) async throws -> Object {
            guard let id = client["client_id"] as? String, !id.isEmpty else { throw Failure.configuration }
            var fields = grant
            fields["resource"] = resource
            var basic: String?
            let secret = client["client_secret"] as? String
            let supported = metadata["token_endpoint_auth_methods_supported"] as? [String] ?? []
            let methods = secret == nil ? ["none"] : ["client_secret_basic", "client_secret_post", "none"]
            let hinted = client["token_endpoint_auth_method"] as? String
            let method = ([hinted].compactMap { $0 } + methods).first { methods.contains($0) && (supported.isEmpty || supported.contains($0)) }
            guard let method else { throw Failure.configuration }
            if method == "client_secret_basic", let secret {
                basic = Data("\(id):\(secret)".utf8).base64EncodedString()
            } else {
                fields["client_id"] = id
                if method == "client_secret_post" { fields["client_secret"] = secret }
            }
            guard let tokens = try await HTTP.request(endpoint("token"), body: Data(form(fields).utf8), basic: basic, form: true),
                  let access = tokens["access_token"] as? String, !access.isEmpty,
                  access.utf8.allSatisfy({ $0 > 32 && $0 < 127 }),
                  (tokens["token_type"] as? String ?? "Bearer").lowercased() == "bearer" else { throw Failure.request }
            return tokens
        }
    }

    /// URLQueryItem alone leaves literal '+' and '&' ambiguities for form decoders.
    static func form(_ fields: [String: String]) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return fields.sorted { $0.key < $1.key }.map { name, value in
            name + "=" + (value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
        }.joined(separator: "&")
    }
}
