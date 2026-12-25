import Foundation

extension MCPOAuth {
    /// Shared with pi's McpOAuthCredentialStore and Fleet. Never hold the file lock across a network request.
    struct Store {
        let home: URL
        let key: String
        let legacy: String

        init(_ signIn: KestrelMCP.SignIn, piHome: URL) {
            home = piHome
            let namespace = "mcp__" + KestrelMCP.namespace(signIn.name)
            let url = KestrelMCPCredentials.Stored.normalized(signIn.url)
            if let space = signIn.space, !space.isEmpty, !KestrelMCPCredentials.Stored.inGlobalConfig(signIn.name, piHome: home) {
                key = "\(namespace)@\(space)|\(url)"
                legacy = "\(namespace)|\(url)"
            } else {
                key = "\(namespace)|\(url)"
                legacy = url
            }
        }

        var file: URL { home.appendingPathComponent("mcp-auth.json") }

        /// Whether a sign-in with a token is kept for the server. Reads only: unlike `load`, it moves no account.
        func signedIn() -> Bool {
            guard let data = try? Data(contentsOf: file), let states = try? JSONSerialization.jsonObject(with: data) as? Object else { return false }
            let state = (states[key] ?? states[legacy]) as? Object
            return (state?["tokens"] as? Object)?["access_token"] is String
        }

        func load() throws -> Object {
            guard FileManager.default.fileExists(atPath: file.path) else { return [:] }
            let data = try Data(contentsOf: file)
            if data.allSatisfy({ [9, 10, 13, 32].contains($0) }) { return [:] }
            guard let states = try JSONSerialization.jsonObject(with: data) as? Object else { throw Failure.storage }
            return try state(in: states)
        }

        /// Only one space may take over a pre-space account. Compare and move it
        /// under the shared file lock before exposing even a still-valid token.
        func state(in states: Object) throws -> Object {
            if let current = states[key] as? Object { return current }
            guard states[key] == nil, let old = states[legacy] as? Object else { return [:] }
            if legacy.hasPrefix("mcp__") { try save(old, replacing: old) }
            return old
        }

        /// Don't bring back a sign-in removed or replaced while a request was in flight. Migrate only the entry we used.
        func save(_ state: Object?, replacing previous: Object? = nil) throws {
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let notes = try PiSettingsFile(url: file).update { states in
                let source = states[key] == nil ? legacy : key
                if let previous, !NSDictionary(dictionary: previous).isEqual(to: states[source] as? Object ?? [:]) {
                    throw Failure.changed
                }
                states[source] = nil
                states[key] = state
                return []
            }
            guard notes.isEmpty else { throw Failure.storage }
        }

        /// pi uses proper-lockfile with a 20s stale threshold and a 25s wait. Other threads/processes reread
        /// after acquiring the lock so a rotating refresh token is spent once. Track ownership across stale takeovers.
        func withRefreshLock<T>(_ operation: () async throws -> T) async throws -> T {
            let hash = KestrelMCPCredentials.credential(key).prefix(16)
            let path = home.appendingPathComponent("mcp-auth-refresh-\(hash).lock").path
            let deadline = ContinuousClock.now + .seconds(25)
            while mkdir(path, 0o700) != 0 {
                guard errno == EEXIST, ContinuousClock.now < deadline else { throw Failure.storage }
                var info = stat()
                if lstat(path, &info) == 0, Date().timeIntervalSince1970 - Double(info.st_mtimespec.tv_sec) > 21 {
                    rmdir(path)
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard fd >= 0 else { throw Failure.storage }
            let pulse = Task {
                while !Task.isCancelled {
                    try await Task.sleep(for: .seconds(5))
                    futimes(fd, nil)
                }
            }
            let result: Result<T, Error>
            do { result = .success(try await operation()) } catch { result = .failure(error) }
            pulse.cancel()
            _ = await pulse.result
            var held = stat(), current = stat()
            if fstat(fd, &held) == 0, lstat(path, &current) == 0, current.st_ino == held.st_ino { rmdir(path) }
            close(fd)
            return try result.get()
        }
    }
}
