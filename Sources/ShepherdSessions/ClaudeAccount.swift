import Darwin
import Foundation
import Security
import ShepherdProtocol

/// The host never imports or exports Claude's OAuth credentials. Both `auth` and threads
/// use this exact config directory: Claude also scopes its macOS Keychain item to it.
public struct ClaudeAccount: Sendable {
    private var executable: URL
    /// Where the active runtime is read, and how its signer is checked; nil for a test's loose stub.
    private let runtimes: HarnessRuntimeStore?
    private let verify: @Sendable (URL) throws -> Void
    let root: URL
    private let keys: any ClaudeAPIKeyStore
    private let managed: Bool
    private let person: @Sendable () -> ClaudePerson?
    private let temporary: URL?

    public init(executable: URL, root: URL) {
        self.executable = executable
        self.root = root
        runtimes = HarnessRuntimeStore(root: root.deletingLastPathComponent().appendingPathComponent("harnesses"))
        verify = ClaudeRelease.verifySigner
        keys = ClaudeKeychain(root: root)
        managed = true
        person = { ClaudePerson.current }
        temporary = nil
    }

    package init(executable: URL, root: URL, keys: any ClaudeAPIKeyStore,
                 person: @escaping @Sendable () -> ClaudePerson? = { nil }, temporary: URL? = nil,
                 runtimes: HarnessRuntimeStore? = nil,
                 verify: @escaping @Sendable (URL) throws -> Void = ClaudeRelease.verifySigner) {
        self.runtimes = runtimes
        self.verify = verify
        self.executable = executable
        self.root = root
        self.keys = keys
        managed = false
        self.person = person
        self.temporary = temporary
    }

    // Recheck the code identity before providing credentials, including after a rollback.
    private func checkRuntime() throws {
        guard let runtimes else { return }
        guard let active = runtimes.active("claude"),
              active.appendingPathComponent("claude").standardizedFileURL.path == executable.standardizedFileURL.path
        else { throw Failure.unavailable }
        try verify(executable)
    }

    /// The program this account runs.
    package var program: URL { executable }

    /// This account on the runtime that is active now: an update or a rollback moves it under a thread
    /// that is already open. Every launch still checks that runtime's signer.
    package func onActiveRuntime() throws -> ClaudeAccount {
        guard let runtimes else { return self }
        guard let active = runtimes.active("claude") else { throw Failure.unavailable }
        var account = self
        account.executable = active.appendingPathComponent("claude")
        return account
    }

    /// Only the signed CLI gets the explicit key. Never merge in the host's credentials or startup hooks.
    package func environment() throws -> [String: String] {
        try checkRuntime()
        var env = try isolatedEnvironment()
        env["ANTHROPIC_API_KEY"] = try keys.read()
        return env
    }

    /// A thread's turn, the one launch that runs the person's commands.
    package func threadEnvironment() throws -> [String: String] {
        var env = try environment()
        if let person = person() {
            // Claude Code writes its own PATH over its commands', and starts MCP servers on it.
            if let path = person.shell[CommandEnvironment.pathKey], !path.isEmpty { env["PATH"] = path }
            env["CLAUDE_CODE_SHELL_PREFIX"] = try ClaudeCommandShell.prefix(root: root, person: person)
        }
        return env
    }

    /// Only an explicit negative status with no saved key means signed out.
    /// Blocking launch preflight; run off the main and session queues.
    func signedIn() throws -> Bool { try keys.read() != nil || subscriptionSignedIn() }

    /// Reads the saved windows, asking Claude Code again once they're a minute old.
    package func subscriptionUsage(now: Double = Date().timeIntervalSince1970) -> (windows: [HostUsageWindow], observedAt: Double?) {
        if (ClaudeUsage.lastObserved(home: root) ?? 0) < now - 60 { try? refreshSubscriptionUsage(now: now) }
        let current = ClaudeUsage.current(home: root)
        return (current.map(\.window), current.map(\.observedAt).min())
    }

    package func hasKey() throws -> Bool { try keys.read() != nil }
    package func saveKey(_ value: String?) throws { try keys.write(value); ClaudeHarness.invalidateModels() }

    /// A thread's TMPDIR. Agents make scratch copies there and delete them recursively, so it is never under the support
    /// folder. macOS is asked for the per-user folder because a host started from an agent's shell inherits that agent's
    /// TMPDIR. The name is short because Unix socket paths hold 103 bytes.
    static func temporaryDirectory(edition: ShepherdEdition = .current) throws -> URL {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let size = confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count)
        guard size > 0, size <= buffer.count else { throw Failure.unavailable }
        let base = String(decoding: buffer.prefix(size - 1).map(UInt8.init(bitPattern:)), as: UTF8.self)
        return URL(fileURLWithPath: base, isDirectory: true)
            .appendingPathComponent(edition == .nightly ? "sh-claude-nightly" : "sh-claude", isDirectory: true)
    }

    func isolatedEnvironment() throws -> [String: String] {
        let config = root.appendingPathComponent("config", isDirectory: true)
        let temporary = try self.temporary ?? Self.temporaryDirectory()
        guard root.isFileURL else { throw Failure.unavailable }
        for directory in [root, config, temporary] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            var info = stat()
            guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else { throw Failure.unavailable }
        }
        if managed { try linkKeychains() }
        return ClaudeOptions.read(root: root).privacyEnvironment.merging(["HOME": root.path, "CLAUDE_CONFIG_DIR": config.path, "TMPDIR": temporary.path,
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8", "DISABLE_UPDATES": "1",
                // No CLAUDE_CODE_SUBPROCESS_ENV_SCRUB: with it set, Claude Code 2.1.354 quietly runs
                // in default mode and asks before writes outside the project, though bypassPermissions was passed.
                "CLAUDE_CODE_DISABLE_CLAUDE_MDS": "1",
                "CLAUDE_CODE_DISABLE_AUTO_MEMORY": "1", "CLAUDE_CODE_DISABLE_BUNDLED_SKILLS": "1"]) { $1 }
    }

    /// macOS finds the login keychain under $HOME/Library/Keychains. The isolated HOME has
    /// none, so Claude's subscription save failed with "A keychain cannot be found". Link only
    /// that directory; the item stays scoped to CLAUDE_CONFIG_DIR, apart from a personal install.
    private func linkKeychains() throws {
        guard let entry = getpwuid(geteuid()), let home = entry.pointee.pw_dir else { throw Failure.unavailable }
        let target = URL(fileURLWithPath: String(cString: home)).appendingPathComponent("Library/Keychains", isDirectory: true)
        let library = root.appendingPathComponent("Library", isDirectory: true)
        let link = library.appendingPathComponent("Keychains")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let existing = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path) {
            if existing == target.path { return }
            try FileManager.default.removeItem(at: link)
        }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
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
        try Self.checkStatusKeys(data)
        let status = try JSONDecoder().decode(Status.self, from: data)
        if code == 1, !status.loggedIn, status.authMethod == nil || status.authMethod == "none" { return false }
        guard code == 0, status.loggedIn, status.authMethod == "claude.ai" else { throw Failure.invalidResponse }
        return true
    }

    /// JSONDecoder collapses duplicate members. Inspect the original UTF-8 key tokens
    /// first, decoding escapes but ignoring strings and keys in nested metadata.
    private static func checkStatusKeys(_ data: Data) throws {
        guard !data.contains(0) else { throw Failure.invalidResponse }
        var seen = Set<String>()
        var depth = 0
        var i = data.startIndex
        while i < data.endIndex {
            let start = i
            let byte = data[i]
            i += 1
            switch byte {
            case UInt8(ascii: "{"): depth += 1
            case UInt8(ascii: "}"): depth -= 1
            case UInt8(ascii: "\""):
                while i < data.endIndex, data[i] != UInt8(ascii: "\"") {
                    i += data[i] == UInt8(ascii: "\\") ? 2 : 1
                }
                guard i < data.endIndex else { throw Failure.invalidResponse }
                i += 1
                guard depth == 1 else { continue }
                let end = i
                while i < data.endIndex, [9, 10, 13, 32].contains(data[i]) { i += 1 }
                guard i < data.endIndex, data[i] == UInt8(ascii: ":") else { continue }
                let key = try JSONDecoder().decode(String.self, from: data[start..<end])
                if key == "loggedIn" || key == "authMethod" {
                    guard seen.insert(key).inserted else { throw Failure.invalidResponse }
                }
            default: break
            }
        }
    }

    package struct Model: Equatable, Sendable {
        package let id: String
        package let effortLevels: [String]
        package var name: String?
        /// Claude Code's `supportsFastMode`: the Fast switch is offered for this model.
        package var fast = false
        /// An absent list isn't the same as an explicit supportsEffort:false.
        var effortKnown = true
    }

    /// The models this account can use, as Claude Code reports them to the Agent SDK's
    /// `initialize` request. That request sends no prompt and uses no tokens.
    ///
    /// These picker suggestions include shipped rows until a subscription catalog downloads.
    /// An API-key account may never get one: its picker uses reportedModels() instead.
    package func availableModels() throws -> (models: [Model], downloading: Bool) {
        let rows = try reportedRows()
        guard Self.isBuiltIn(rows) else { return (Self.models(from: rows), false) }
        return (Self.shipped(over: Self.models(from: rows)), try !hasKey())
    }

    /// The account's own catalog, once Claude Code has downloaded it, or again where it had one (new models). The download runs
    /// behind an open CLI, which goes on reporting the list it opened with: so keep one open and ask new ones. Blocking, for up
    /// to `wait` seconds, or `refresh` where there was a catalog; nil when none came.
    package func downloadedModels(wait: TimeInterval = 30, refresh: TimeInterval = 10) throws -> [Model]? {
        let deadline = Date().addingTimeInterval(wait)
        return try control(["subtype": "initialize"]) { response in
            var rows = try Self.rows(response), pause = 0.25
            if !Self.isBuiltIn(rows) {
                Thread.sleep(forTimeInterval: refresh)
                rows = try reportedRows()
                return Self.isBuiltIn(rows) ? nil : Self.models(from: rows)
            }
            while Self.isBuiltIn(rows) {
                guard Date().addingTimeInterval(pause) < deadline else { return nil }
                Thread.sleep(forTimeInterval: pause)
                pause = min(pause * 2, 2)
                if let next = try? reportedRows() { rows = next }
            }
            return Self.models(from: rows)
        }
    }

    /// An API key may never receive a subscription catalog. The picker and launch
    /// validator both use the CLI's actual aliases/resolved IDs for that account;
    /// shipped suggestions are not evidence of access or effort support.
    func reportedModels() throws -> [Model] {
        let rows = try reportedRows()
        let models: [Model]
        if Self.isBuiltIn(rows), try !hasKey() {
            guard let downloaded = try downloadedModels() else { throw Failure.unavailable }
            models = downloaded
        } else {
            models = Self.models(from: rows)
        }
        guard !models.isEmpty else { throw Failure.unavailable }
        return models
    }

    private func reportedRows() throws -> [[String: Any]] { try control(["subtype": "initialize"]) { try Self.rows($0) } }

    /// Claude Code's catalog as of 2.1.358, for the moment before an account's own has downloaded.
    static let shipped: [Model] = {
        let all = ClaudeAdapter.effortLevels
        return [Model(id: "claude-opus-5-6", effortLevels: all, name: "Opus 5.6"),
                Model(id: "claude-fable-5-2", effortLevels: all, name: "Fable 5.2", fast: true),
                Model(id: "claude-sonnet-5-6", effortLevels: all, name: "Sonnet 5.6"),
                Model(id: "claude-haiku-5-5", effortLevels: all, name: "Haiku 5.5"),
                Model(id: "claude-opus-5-5", effortLevels: all, name: "Opus 5.5", fast: true),
                Model(id: "claude-sonnet-5-5", effortLevels: all, name: "Sonnet 5.5"),
                Model(id: "claude-fable-5-1", effortLevels: all, name: "Fable 5.1"),
                Model(id: "claude-haiku-4-5-20251001", effortLevels: [], name: "Haiku 4.5"),
                Model(id: "claude-sonnet-5", effortLevels: all, name: "Sonnet 5"),
                Model(id: "claude-opus-5", effortLevels: all, name: "Opus 5", fast: true),
                Model(id: "claude-fable-5", effortLevels: all, name: "Fable 5"),
                Model(id: "claude-opus-4-8", effortLevels: all, name: "Opus 4.8", fast: true),
                Model(id: "claude-opus-4-7", effortLevels: all, name: "Opus 4.7"),
                Model(id: "claude-opus-4-6", effortLevels: all.filter { $0 != "xhigh" }, name: "Opus 4.6")]
    }()

    /// `shipped` behind the built-in models, whose order and default stand. A built-in one newer than `shipped` goes by its id,
    /// which says its version as "Opus" doesn't.
    static func shipped(over builtIn: [Model]) -> [Model] {
        builtIn.map { model in
            if let known = shipped.first(where: { $0.id == model.id }) { return known }
            var model = model
            model.name = nil
            return model
        } + shipped.filter { known in !builtIn.contains { $0.id == known.id } }
    }

    private static func rows(_ response: [String: Any]) throws -> [[String: Any]] {
        guard let rows = response["models"] as? [[String: Any]] else { throw Failure.invalidResponse }
        return rows
    }

    /// The built-in list names each row by its alias alone (`opus`, "Opus"); the catalog says the version ("Opus 5.6").
    static func isBuiltIn(_ reported: [[String: Any]]) -> Bool {
        reported.contains { row in
            guard let value = row["value"] as? String, let name = row["displayName"] as? String else { return false }
            // A model named by its whole id has a version too.
            return !value.contains(where: \.isNumber) && name.caseInsensitiveCompare(value) == .orderedSame
        }
    }

    /// Asks Claude Code for the plan's limit windows (the Agent SDK's `get_usage`, as T3 Code
    /// reads them). Like `initialize`, it sends no prompt and uses no tokens. Rate-limit events
    /// only arrive near a limit, so without this the meter would stay empty.
    package func refreshSubscriptionUsage(now: Double = Date().timeIntervalSince1970) throws {
        let generation = try ClaudeUsage.generation(home: root)
        let response = try control(["subtype": "initialize"], ["subtype": "get_usage", "skip_behaviors": true]) { $0 }
        guard response["rate_limits_available"] as? Bool == true, let limits = response["rate_limits"] as? [String: Any] else { return }
        ClaudeUsage.record(limits, home: root, generation: generation, now: now)
    }

    /// One short-lived CLI that answers control requests. It stays open while `use` has the last request's response.
    private func control<Result>(_ requests: [String: Any]..., use: ([String: Any]) throws -> Result) throws -> Result {
        try checkRuntime()
        let process = Process()
        process.executableURL = executable
        process.arguments = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                             "--setting-sources", "user", "--strict-mcp-config", "--disable-slash-commands"]
        var env = try environment()
        env["NO_COLOR"] = "1"
        process.environment = env
        process.currentDirectoryURL = root
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { try? input.fileHandleForWriting.close(); Self.stop(process) }
        var lines = Data()
        for (index, request) in requests.enumerated() {
            let frame: [String: Any] = ["type": "control_request", "request_id": "shepherd-\(index)", "request": request]
            lines += try JSONSerialization.data(withJSONObject: frame) + Data([10])
        }
        try input.fileHandleForWriting.write(contentsOf: lines)
        let wanted = "shepherd-\(requests.count - 1)"
        let reader = output.fileHandleForReading
        let deadline = Date().addingTimeInterval(15)
        var buffer = Data()
        while Date() < deadline {
            var source = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&source, 1, Int32(max(1, deadline.timeIntervalSinceNow * 1000)))
            if ready < 0, errno == EINTR { continue }
            guard ready > 0, let chunk = try ClaudeToolRelay.chunk(reader) else { break }
            buffer.append(chunk)
            if buffer.count > 1_048_576 { throw Failure.invalidResponse }
            while let end = buffer.firstIndex(of: 10) {
                let line = buffer[..<end]
                buffer.removeSubrange(...end)
                guard let frame = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      frame["type"] as? String == "control_response",
                      let reply = frame["response"] as? [String: Any], reply["request_id"] as? String == wanted else { continue }
                guard reply["subtype"] as? String == "success", let response = reply["response"] as? [String: Any] else {
                    throw Failure.invalidResponse
                }
                return try use(response)
            }
        }
        throw Failure.unavailable
    }

    /// Name each row by the model it runs, as T3 Code does: Claude Code's `opus` row becomes
    /// `claude-opus-5-6`, so the picker shows versions. `default` is only a pointer; the model it
    /// resolves to moves first and becomes the picker's default. A context variant such as
    /// `opus[1m]` keeps its own value, since its resolved ID drops the suffix.
    static func models(from reported: [[String: Any]]) -> [Model] {
        var seen = Set<String>(), result = [Model](), first: Model?
        for row in reported {
            guard let value = row["value"] as? String, validModel(value) else { continue }
            let resolved = (row["resolvedModel"] as? String).flatMap { validModel($0) ? $0 : nil }
            let id = value.contains("[") ? value : resolved ?? value
            let supports = row["supportsEffort"] as? Bool
            let reportedLevels = row["supportedEffortLevels"] as? [String]
            let levels = supports == false ? [] : (reportedLevels ?? []).filter { $0 == "off" || ClaudeAdapter.effortLevels.contains($0) }
            let plain = supports == false || (supports == nil && reportedLevels?.isEmpty == true)
            let name = (row["displayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let model = Model(id: id, effortLevels: levels,
                              name: name?.isEmpty == false ? name : nil, fast: row["supportsFastMode"] as? Bool == true,
                              effortKnown: plain || !levels.isEmpty)
            if value == "default" {
                if resolved != nil { first = model }
                continue
            }
            if seen.insert(id).inserted { result.append(model) }
        }
        if var first {
            // A pointer with no effort metadata must not discard the actual row's levels.
            let actual = result.first { $0.id == first.id }
            if !first.effortKnown, let actual, actual.effortKnown { first = actual }
            first.name = actual?.name
            result.removeAll { $0.id == first.id }
            result.insert(first, at: 0)
        }
        return result
    }

    /// Model values go on the CLI's argv. Accept Claude's alias and ID shapes only.
    static func validModel(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 80 && !id.hasPrefix("-")
            && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-._[]".contains($0)) }
    }

    package func logout() throws {
        ClaudeHarness.invalidateModels()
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

    package enum LoginFailure: Error {
        case keychain, rejected, verification
    }

    // Claude passes a loopback flow to BROWSER but prints a different, manual flow.
    // Keep the native URL in a private pipe; neither URL nor the code belongs on disk.
    private final class BrowserLink: Sendable {
        let directory: URL
        let reader: FileHandle
        init() throws {
            let directory = URL(fileURLWithPath: "/tmp/shepherd-claude-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            self.directory = directory
            let pipe = directory.appendingPathComponent("link")
            do {
                guard mkfifo(pipe.path, 0o600) == 0 else { throw Failure.unavailable }
                let fd = Darwin.open(pipe.path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
                guard fd >= 0 else { throw Failure.unavailable }
                reader = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                try PiHome.write(Data("#!/bin/sh\nprintf '%s\\n' \"$1\" > '\(pipe.path)'\n".utf8),
                                 to: directory.appendingPathComponent("browser"), mode: 0o700)
            } catch {
                try? FileManager.default.removeItem(at: directory)
                throw error
            }
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        func read(into buffer: inout Data, source: inout pollfd) -> URL? {
            // A nonblocking FIFO may return just part of the URL. Leave it in
            // the poll set until the newline, even if the first read was interrupted.
            var bytes = [UInt8](repeating: 0, count: 8192)
            let count = Darwin.read(reader.fileDescriptor, &bytes, bytes.count)
            if count < 0 && (errno == EINTR || errno == EAGAIN) { return nil }
            guard count > 0 else { source.fd = -1; return nil }
            buffer.append(contentsOf: bytes.prefix(count))
            guard buffer.count <= 8192 else { source.fd = -1; return nil }
            guard let end = buffer.firstIndex(of: 10) else { return nil }
            source.fd = -1
            guard let line = String(data: buffer[..<end], encoding: .utf8),
                  let parts = URLComponents(string: line),
                  parts.scheme == "https", parts.host == "claude.com", parts.path == "/cai/oauth/authorize",
                  parts.port == nil, parts.user == nil, parts.password == nil, parts.fragment == nil,
                  let redirects = parts.queryItems?.filter({ $0.name == "redirect_uri" }), redirects.count == 1,
                  let redirect = redirects.first?.value, let callback = URLComponents(string: redirect),
                  callback.scheme == "http", callback.host == "localhost", callback.port != nil,
                  callback.user == nil, callback.password == nil, callback.path == "/callback" else { return nil }
            return parts.url
        }
    }

    package func login(answers: AsyncStream<String>, open: @escaping @MainActor @Sendable (URL?, URL?) -> Bool) async throws {
        let process = try auth("login")
        let browser = try BrowserLink()
        process.environment?["BROWSER"] = browser.directory.appendingPathComponent("browser").path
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
            let (links, challenges) = AsyncThrowingStream<(URL?, URL?), Error>.makeStream()
            let (issues, issue) = AsyncStream<LoginFailure>.makeStream(bufferingPolicy: .bufferingNewest(1))
            Thread.detachNewThread {
                defer { issue.finish(); challenges.finish() }
                do {
                    var buffer = Data()
                    var browserBytes = Data()
                    var manual: URL?, local: URL?
                    var sources = [pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0),
                                   pollfd(fd: browser.reader.fileDescriptor, events: Int16(POLLIN), revents: 0)]
                    // The CLI can invoke BROWSER before or after it prints the manual link.
                    // Don't block draining diagnostics on either one, or depend on both.
                    while true {
                        guard poll(&sources, 2, -1) >= 0 else {
                            if errno == EINTR { continue }
                            throw Failure.unavailable
                        }
                        if sources[1].revents != 0 {
                            if let url = browser.read(into: &browserBytes, source: &sources[1]) {
                                local = url
                                challenges.yield((manual, local))
                            }
                        }
                        guard sources[0].revents != 0 else { continue }
                        let bytes = try ClaudeToolRelay.chunk(output.fileHandleForReading)
                        if let bytes { buffer.append(bytes) } else { buffer.append(10) }
                        while let end = buffer.firstIndex(of: 10) {
                            let line = String(decoding: buffer[..<end], as: UTF8.self)
                            buffer.removeSubrange(...end)
                            if manual == nil, let url = Self.authorizationURL(line) {
                                manual = url
                                challenges.yield((manual, local))
                            } else {
                                // Classify locally. Never forward raw CLI output or credentials.
                                let detail = line.lowercased()
                                if detail.contains("keychain"), ["denied", "locked", "failed", "unable", "error", "rejected"].contains(where: detail.contains) {
                                    issue.yield(.keychain)
                                } else if detail.contains("invalid_grant") || detail.contains("invalid code") {
                                    issue.yield(.rejected)
                                }
                            }
                        }
                        if bytes == nil { break }
                        if buffer.count > 65_536 { throw Failure.invalidResponse }
                    }
                } catch { challenges.finish(throwing: error) }
            }
            for try await (manual, local) in links {
                try Task.checkCancellation()
                guard await open(manual, local) else { throw CancellationError() }
            }
            let succeeded = await exits.first(where: { _ in true })
            try Task.checkCancellation()
            let problem = await issues.first(where: { _ in true })
            guard succeeded == true else { throw problem ?? Failure.unavailable }
            guard (try? subscriptionSignedIn()) == true else { throw problem ?? LoginFailure.verification }
            ClaudeHarness.invalidateModels()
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
struct ClaudeKeychain: ClaudeAPIKeyStore {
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
