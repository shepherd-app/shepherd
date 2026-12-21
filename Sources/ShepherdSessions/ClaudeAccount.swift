import Darwin
import Foundation
import Security
import ShepherdProtocol

/// The host never imports or exports Claude's OAuth credentials. Both `auth` and threads
/// use this exact config directory: Claude also scopes its macOS Keychain item to it.
public struct ClaudeAccount: Sendable {
    private let executable: URL
    private let root: URL
    private let keys: any ClaudeAPIKeyStore
    private let managed: Bool

    public init(executable: URL, root: URL) {
        self.executable = executable
        self.root = root
        keys = ClaudeKeychain(root: root)
        managed = true
    }

    package init(executable: URL, root: URL, keys: any ClaudeAPIKeyStore) {
        self.executable = executable
        self.root = root
        self.keys = keys
        managed = false
    }

    // Recheck the code identity before providing credentials, including after a rollback.
    private func checkRuntime() throws {
        guard managed else { return }
        let store = HarnessRuntimeStore(root: root.deletingLastPathComponent().appendingPathComponent("harnesses"))
        guard let active = store.active("claude"),
              active.appendingPathComponent("claude").standardizedFileURL.path == executable.standardizedFileURL.path
        else { throw Failure.unavailable }
        try ClaudeRelease.verifySigner(executable)
    }

    /// Only the signed CLI gets the explicit key. Never merge in the host's credentials or startup hooks.
    package func environment() throws -> [String: String] {
        try checkRuntime()
        var env = try isolatedEnvironment()
        env["ANTHROPIC_API_KEY"] = try keys.read()
        return env
    }

    /// Blocking launch preflight; run off the main and session queues.
    public func isSignedIn() -> Bool {
        do {
            if try keys.read() != nil { return true }
            return try subscriptionSignedIn()
        } catch { return false }
    }

    package func subscriptionUsage() -> (windows: [HostUsageWindow], observedAt: Double?) {
        let current = ClaudeUsage.current(home: root)
        return (current.map(\.window), current.map(\.observedAt).min())
    }

    package func hasKey() throws -> Bool { try keys.read() != nil }
    package func saveKey(_ value: String?) throws { try keys.write(value) }

    func isolatedEnvironment() throws -> [String: String] {
        let config = root.appendingPathComponent("config", isDirectory: true)
        let temporary = root.appendingPathComponent("tmp", isDirectory: true)
        guard root.isFileURL else { throw Failure.unavailable }
        for directory in [root, config, temporary] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            var info = stat()
            guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else { throw Failure.unavailable }
        }
        return ["HOME": root.path, "CLAUDE_CONFIG_DIR": config.path, "TMPDIR": temporary.path,
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8", "DISABLE_UPDATES": "1",
                "CLAUDE_CODE_SUBPROCESS_ENV_SCRUB": "1", "CLAUDE_CODE_DISABLE_CLAUDE_MDS": "1",
                "CLAUDE_CODE_DISABLE_AUTO_MEMORY": "1", "CLAUDE_CODE_DISABLE_BUNDLED_SKILLS": "1"]
    }

    private enum Failure: Error { case unavailable, invalidResponse }

    private func auth(_ command: String) throws -> Process {
        try checkRuntime()
        let process = Process()
        process.executableURL = executable
        process.arguments = command == "login" ? ["auth", command, "--claudeai"] : ["auth", command]
        var env = try isolatedEnvironment()
        // The requesting client, not the headless host, presents the printed login link.
        env["BROWSER"] = "/usr/bin/true"
        env["NO_COLOR"] = "1"
        process.environment = env
        process.currentDirectoryURL = root
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return process
    }

    private static func stop(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }

    private func command(_ name: String) throws -> (Int32, Data) {
        let process = try auth(name)
        let output = Pipe()
        if name == "status" { process.standardOutput = output }
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        DispatchQueue.global().asyncAfter(deadline: .now() + 15) { [weak process] in
            if let process { Self.stop(process) }
        }
        let data = name == "status" ? output.fileHandleForReading.readDataToEndOfFile() : Data()
        guard exited.wait(timeout: .now() + 18) == .success, process.terminationReason == .exit else { throw Failure.unavailable }
        return (process.terminationStatus, data)
    }

    package func subscriptionSignedIn() throws -> Bool {
        struct Status: Decodable {
            let loggedIn: Bool
            let authMethod: String?
        }
        let (code, data) = try command("status")
        let status = try JSONDecoder().decode(Status.self, from: data)
        if code == 1, !status.loggedIn { return false }
        guard code == 0, status.loggedIn, status.authMethod == "claude.ai" else { throw Failure.invalidResponse }
        return true
    }

    package func logout() throws {
        guard try command("logout").0 == 0 else { throw Failure.unavailable }
        try ClaudeUsage.clear(home: root)
    }

    /// Only forward an authorization challenge, never CLI diagnostics or callback URLs.
    static func authorizationURL(_ line: String) -> URL? {
        for word in line.split(whereSeparator: \.isWhitespace) where word.hasPrefix("https://") {
            guard let url = URL(string: String(word)), url.user == nil, url.password == nil, url.port == nil,
                  let host = url.host, ["claude.ai", "claude.com", "console.anthropic.com", "platform.claude.com"].contains(host),
                  url.path == "/oauth/authorize", url.query != nil, url.fragment == nil else { continue }
            return url
        }
        return nil
    }

    package func login(answers: AsyncStream<String>, open: @escaping @MainActor @Sendable (URL) -> Bool) async throws {
        let process = try auth("login")
        try ClaudeUsage.clear(home: root)
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output
        let writer = input.fileHandleForWriting
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else { throw Failure.unavailable }
        try Task.checkCancellation()
        // The callback can fire before the final pipe read. Install it before
        // launch instead of waiting on a different executor's RunLoop after EOF.
        let (exits, completion) = AsyncStream<Bool>.makeStream()
        process.terminationHandler = { cli in
            completion.yield(cli.terminationReason == .exit && cli.terminationStatus == 0)
            completion.finish()
        }
        try process.run()
        defer { try? writer.close(); Self.stop(process) }
        try await withTaskCancellationHandler {
            let relay = Task {
                for await answer in answers {
                    try writer.write(contentsOf: Data((answer + "\n").utf8))
                }
            }
            defer { relay.cancel() }
            // Drain the pipe independently of Swift concurrency. The CLI can wait
            // for stdin while the client is still processing its login link.
            let (links, challenges) = AsyncThrowingStream<URL, Error>.makeStream()
            Thread.detachNewThread {
                defer { challenges.finish() }
                do {
                    var buffer = Data()
                    var presented = false
                    while let bytes = try ClaudeToolRelay.chunk(output.fileHandleForReading) {
                        if presented { continue }
                        buffer.append(bytes)
                        while let end = buffer.firstIndex(of: 10) {
                            let line = String(decoding: buffer[..<end], as: UTF8.self)
                            buffer.removeSubrange(...end)
                            if let url = Self.authorizationURL(line) {
                                challenges.yield(url)
                                presented = true
                                break
                            }
                        }
                        if buffer.count > 65_536 { throw Failure.invalidResponse }
                    }
                } catch { challenges.finish(throwing: error) }
            }
            for try await url in links {
                try Task.checkCancellation()
                guard await open(url) else { throw CancellationError() }
            }
            let succeeded = await exits.first(where: { _ in true })
            try Task.checkCancellation()
            guard succeeded == true, try subscriptionSignedIn() else { throw Failure.unavailable }
            try ClaudeUsage.clear(home: root)
        } onCancel: { Self.stop(process) }
    }
}

package protocol ClaudeAPIKeyStore: Sendable {
    func read() throws -> String?
    func write(_ key: String?) throws
}

/// Distinct from both Claude's native Keychain entry and the other harnesses. Keychain
/// errors must not silently switch a paid API request to the subscription or vice versa.
private struct ClaudeKeychain: ClaudeAPIKeyStore {
    let root: URL

    private func query() throws -> [String: Any] {
        guard let id = Bundle.main.bundleIdentifier, id.hasPrefix("com.bailycase.shepherd") else {
            throw CocoaError(.fileReadNoPermission)
        }
        return [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: id + ".claude.api-key",
                kSecAttrAccount as String: root.standardizedFileURL.path, kSecUseDataProtectionKeychain as String: false]
    }

    func read() throws -> String? {
        // Standalone launch fixtures have no app identity and must never query a real Keychain.
        guard Bundle.main.bundleIdentifier?.hasPrefix("com.bailycase.shepherd") == true else { return nil }
        var request = try query()
        request[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data, let value = String(data: data, encoding: .utf8),
              !value.isEmpty else { throw CocoaError(.fileReadUnknown) }
        return value
    }

    func write(_ key: String?) throws {
        var request = try query()
        guard let key else {
            let status = SecItemDelete(request as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw CocoaError(.fileWriteUnknown) }
            return
        }
        let update = [kSecValueData as String: Data(key.utf8)]
        var status = SecItemUpdate(request as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            request[kSecAttrLabel as String] = "Shepherd Claude Code API key"
            request[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            request[kSecValueData as String] = Data(key.utf8)
            status = SecItemAdd(request as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw CocoaError(.fileWriteUnknown) }
    }
}
