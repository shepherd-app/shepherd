import CryptoKit
import Foundation
import Security
import ShepherdProtocol

/// Muse owns the Mac's shared browser login. The optional, higher-priority key belongs only
/// to this Shepherd support root. Never put that key into the account-control process.
public struct MuseAccounts: Sendable {
    let home: URL
    private let executable: @Sendable () -> URL?
    private let readKey: @Sendable () throws -> String?
    private let writeKey: @Sendable (String?) throws -> Void
    private let limits: Limits

    /// Seconds. `loginSettle`/`logoutSettle` is how long Muse gets to finish saving and exit by
    /// itself after a change. `readSettle` drains what else the process says after its answer so a
    /// late conflicting reply cannot pass for an account state on timing alone.
    package struct Limits: Sendable {
        package var read: TimeInterval = 12, login: TimeInterval = 300, loginSettle: TimeInterval = 5, logoutSettle: TimeInterval = 2,
            readSettle: TimeInterval = 2
        package init() {}
    }

    /// Test runners and standalone tools must never access the Mac’s shared login or Keychain.
    package static func supportsApp(_ identifier: String?) -> Bool {
        guard let identifier else { return false }
        return [ShepherdEdition.mainBundleIdentifier, ShepherdEdition.nightlyBundleIdentifier,
                "com.bailycase.shepherd.dev"].contains(identifier)
    }

    public init(home: URL) {
        let root = home.deletingLastPathComponent().appendingPathComponent("harnesses", isDirectory: true)
        let key = MuseKey(home: home)
        self.init(home: home, executable: {
            guard key.enabled,
                  let binary = HarnessRuntimeStore(root: root).active("muse")?.appendingPathComponent("Helpers/muse"),
                  (try? MuseDistribution.verify(binary)) != nil else { return nil }
            return binary
        }, readKey: { try key.read() }, writeKey: { try key.write($0) })
    }

    package init(home: URL, executable: @escaping @Sendable () -> URL?,
                 readKey: @escaping @Sendable () throws -> String?, writeKey: @escaping @Sendable (String?) throws -> Void,
                 limits: Limits = Limits()) {
        self.limits = limits
        self.home = home
        self.executable = executable
        self.readKey = readKey
        self.writeKey = writeKey
    }

    public func environment() throws -> [String: String] {
        guard let key = try readKey() else { return [:] }
        return ["META_API_KEY": key]
    }

    package func setKey(_ value: String?) throws {
        let key = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let key {
            guard !key.isEmpty, key.utf8.count <= 8192, !key.hasPrefix("$"),
                  key.utf8.allSatisfy({ (33...126).contains($0) }) else {
                throw RemoteCreateAgentError("Enter a Meta API key, not a variable or a value containing spaces.")
            }
        }
        try writeKey(key)
        MuseUsage.clear(home: home)
    }

    package func inventory() -> [HostProviderStatus] {
        inventory {
            let answer = try exchange(.read)
            return (answer.state, answer.label)
        }
    }

    func inventory(read: () throws -> (state: String?, label: String?)) -> [HostProviderStatus] {
        var subscription = HostProviderStatus(id: "meta", name: "Meta", badge: "Subscription", auth: .checkFailed)
        var key = HostProviderStatus(id: "meta-api", name: "Meta", badge: "API key", auth: .notSignedIn)
        do {
            if try readKey() != nil {
                key.auth = .apiKey
                key.detail = "Saved in Shepherd · overrides subscription"
            }
        } catch {
            key.auth = .checkFailed
            key.problem = MuseKey.unavailable.message
        }
        do {
            let state = try read()
            switch state.state {
            case "loggedOut": subscription.auth = .notSignedIn
            case "accountLogin":
                subscription.auth = .signedIn
                subscription.detail = state.label
                if key.auth != .apiKey, key.problem == nil { MuseUsage.apply(to: &subscription, home: home) }
            default: throw Self.unsupported
            }
        } catch let error as RemoteCreateAgentError {
            subscription.problem = error.message
        } catch {
            subscription.problem = Self.unavailable.message
        }
        return [subscription, key]
    }

    package func login(challenge: @escaping @Sendable (String, String) -> Void) throws {
        MuseUsage.clear(home: home)
        Self.clearKeychainMetaSlot(home: home)
        let before = try exchange(.login, challenge: challenge)
        // Meta granting the login is not Muse having saved it. Ask a fresh process, once: on any
        // other answer say so, and neither touch what Muse saved nor start another login.
        try Task.checkCancellation()
        let saved: Frame.Payload
        do { saved = try exchange(.read) } catch is CancellationError { throw CancellationError() } catch { throw Self.unverified }
        guard saved.state == "accountLogin" else { throw Self.unverified }
        // MSP exposes no grant identifier linking loginCompleted to account/read. A readable
        // session that predates this challenge could simply have refreshed itself.
        guard before.state == "loggedOut" else {
            throw RemoteCreateAgentError("Muse Code is signed in, but we couldn’t verify whether it saved this new sign-in.")
        }
    }

    package func logout() throws {
        try FleetMuseAuth.logout(home: home) { validate in
            try exchange(.logout, beforeLogout: validate).state == "loggedOut"
        }
        MuseUsage.clear(home: home)
    }

    /// Removes a pre-file-backend `"storage": "keychain"` Meta slot from `config/muse/auth.json`.
    /// With `TBH_CREDENTIAL_BACKEND=file`, Muse refuses to overwrite a keychain-referenced slot (FM-008),
    /// causing every subsequent sign-in attempt to fail until the stale slot is cleared.
    static func clearKeychainMetaSlot(home: URL) {
        let file = home.appendingPathComponent("config/muse/auth.json")
        guard let data = try? Data(contentsOf: file),
              var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              var providers = object["providers"] as? [String: Any],
              let meta = providers["meta"] as? [String: Any],
              meta["storage"] as? String == "keychain" else { return }
        providers.removeValue(forKey: "meta")
        if providers.isEmpty {
            try? FileManager.default.removeItem(at: file)
            return
        }
        object["providers"] = providers
        guard let updated = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
        try? updated.write(to: file, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    private static let unavailable = RemoteCreateAgentError("Couldn’t access Muse Code accounts. Update Muse Code on the host and try again.")
    private static let unsupported = RemoteCreateAgentError("This version of Muse Code doesn’t support account access. Update Muse Code on the host.")
    private static let unverified = RemoteCreateAgentError("Meta approved the sign-in, but Muse Code can’t read the account afterwards. Check the account here before signing in again.")
    private enum Operation { case read, login, logout }

    // Meta's public schema/msp/experimental/msp.schema.json. Opt in per connection and
    // require both the negotiated tier and an understood account/read before any mutation.
    private struct Frame {
        struct Payload: Decodable {
            var experimentalApi: Bool?
            var state, label, verificationUrl, userCode, outcome: String?
        }
        // JSONDecoder collapses duplicate object members. Check key tokens on the
        // original UTF-8 line, including escaped spellings, before trusting its values.
        static func parse(_ line: Data) throws -> Frame {
            let whitespace: Set<UInt8> = [9, 13, 32]
            guard line.first(where: { !whitespace.contains($0) }) == UInt8(ascii: "{"),
                  !line.contains(0) else { throw MuseAccounts.unsupported }
            let decoder = JSONDecoder()
            let shape = try decoder.decode(Shape.self, from: line)
            // A notification this exchange ignores may carry params this version does not
            // know: arrays, numbers, anything well-formed. But duplicate top-level keys
            // always fail closed on every frame: which copy a decoder honors must never
            // decide what a frame is. Nested keys and the payload only matter where their
            // values decide something: replies and account/loginCompleted.
            let relevant = shape.id != nil || shape.method == "account/loginCompleted"
            var objects: [Set<String>] = []
            var start: Int?
            var escaped = false
            for i in line.indices {
                let byte = line[i]
                if let quote = start {
                    if escaped { escaped = false; continue }
                    if byte == UInt8(ascii: "\\") { escaped = true; continue }
                    guard byte == UInt8(ascii: "\"") else { continue }
                    start = nil
                    var next = i + 1
                    while next < line.endIndex && whitespace.contains(line[next]) { next += 1 }
                    if next < line.endIndex, line[next] == UInt8(ascii: ":") {
                        let key = try decoder.decode(String.self, from: line[quote...i])
                        guard !objects.isEmpty else { throw MuseAccounts.unsupported }
                        let duplicate = !objects[objects.count - 1].insert(key).inserted
                        if duplicate, objects.count == 1 || relevant { throw MuseAccounts.unsupported }
                    }
                } else {
                    switch byte {
                    case UInt8(ascii: "\""): start = i
                    case UInt8(ascii: "{"): objects.append([])
                    case UInt8(ascii: "}"): _ = objects.popLast()
                    default: break
                    }
                }
            }
            var result: Payload?, params: Payload?
            if relevant {
                if shape.id != nil {
                    result = try decoder.decode(ResultBox.self, from: line).result
                } else {
                    params = try decoder.decode(ParamsBox.self, from: line).params
                }
            }
            return Frame(jsonrpc: shape.jsonrpc, id: shape.id, method: shape.method,
                         result: result, params: params, error: shape.error)
        }

        private struct Shape: Decodable {
            private enum Key: CodingKey { case jsonrpc, id, method, result, params, error }

            init(from decoder: Decoder) throws {
                let fields = try decoder.container(keyedBy: Key.self)
                jsonrpc = try fields.decode(String.self, forKey: .jsonrpc)
                // Presence matters even for null. Don't let a mixed envelope become a
                // notification or a success reply through decodeIfPresent.
                error = fields.contains(.error) ? RPCError() : nil
                if fields.contains(.id) {
                    guard !fields.contains(.method), !fields.contains(.params) else { throw MuseAccounts.unsupported }
                    id = try fields.decode(Int.self, forKey: .id)
                    method = nil
                } else {
                    guard !fields.contains(.result), error == nil else { throw MuseAccounts.unsupported }
                    id = nil
                    method = try fields.decode(String.self, forKey: .method)
                }
            }

            let jsonrpc: String
            let id: Int?
            let method: String?
            let error: RPCError?
        }

        private struct ResultBox: Decodable { var result: Payload? }
        private struct ParamsBox: Decodable { var params: Payload? }

        let jsonrpc: String
        let id: Int?
        let method: String?
        let result, params: Payload?
        // Never decode or surface provider error text. A response with both an
        // error and a result cannot confirm a login or logout.
        struct RPCError: Decodable {}
        let error: RPCError?
    }

    /// For login, return the state read in this process before starting the challenge,
    /// but only once Muse reports a grant.
    private func exchange(_ operation: Operation, beforeLogout: @escaping () throws -> Void = {}, challenge: (@Sendable (String, String) -> Void)? = nil) throws -> Frame.Payload {
        guard let executable = executable() else { throw RemoteCreateAgentError("Install Muse Code on the host first.") }
        var environment = MuseHarness.environment(home: home, inherited: ProcessInfo.processInfo.environment)
        environment.removeValue(forKey: "META_API_KEY")
        let initialize = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"shepherd","version":"1"},"capabilities":{"experimentalApi":true}}}"#
        var buffer = Data(), answer: Frame.Payload?, priorAccount: Frame.Payload?
        var expected = 1, received = 0, earlyBytes = 0
        do {
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let command = try BoundedCommand.run([executable.path, "serve"] + MuseConfiguration.contributorArguments(false), directory: home, directoryFD: nil, environment: environment,
                                       input: Data((initialize + "\n").utf8), timeout: operation == .login ? limits.login : limits.read,
                                       outputLimit: 1 << 20, exchange: { chunk in
                received += chunk.count
                buffer.append(chunk)
                var outgoing = Data()
                while let end = buffer.firstIndex(of: 10) {
                    // A line whose first byte predates a queued request predates the
                    // request, however its last byte lines up with the write.
                    let predates = earlyBytes > 0
                    let frame = try Frame.parse(buffer[..<end])
                    let queued = !outgoing.isEmpty
                    earlyBytes = max(0, earlyBytes - (buffer.distance(from: buffer.startIndex, to: end) + 1))
                    buffer.removeSubrange(...end)
                    guard frame.jsonrpc == "2.0" else { throw Self.unsupported }
                    if frame.id == nil {
                        // Anything else talking while the exchange runs is not this
                        // exchange's business, whenever its bytes arrive.
                        guard frame.method == "account/loginCompleted" else { continue }
                        guard !queued, !predates, operation == .login, expected == 4 else { throw Self.unsupported }
                        guard frame.params?.outcome == "granted" else {
                            throw RemoteCreateAgentError("Meta sign-in didn’t finish. Try signing in again.")
                        }
                        answer = priorAccount
                        return nil
                    }
                    guard !queued, !predates, frame.id == expected, frame.method == nil, frame.error == nil,
                          let result = frame.result else { throw Self.unsupported }
                    expected += 1
                    switch frame.id {
                    case 1:
                        guard result.experimentalApi == true else { throw Self.unsupported }
                        outgoing.append(Data(#"{"jsonrpc":"2.0","method":"initialized"}"#.utf8) + [10])
                        outgoing.append(Data(#"{"jsonrpc":"2.0","id":2,"method":"account/read"}"#.utf8) + [10])
                    case 2:
                        guard result.state == "accountLogin" || result.state == "loggedOut" else {
                            // account/logout would also erase the CLI's own saved key.
                            if result.state == "apiKey" || result.state == "envKey" {
                                throw RemoteCreateAgentError("A Muse Code API key takes priority on this Mac. Remove it in Muse Code before using a subscription.")
                            }
                            throw Self.unsupported
                        }
                        switch operation {
                        case .read: answer = result; return nil
                        case .login:
                            priorAccount = result
                            outgoing.append(Data(#"{"jsonrpc":"2.0","id":3,"method":"account/loginStart","params":{"type":"deviceCode"}}"#.utf8) + [10])
                        case .logout:
                            guard result.state == "accountLogin" else { answer = Frame.Payload(); return nil }
                            try beforeLogout()
                            outgoing.append(Data(#"{"jsonrpc":"2.0","id":3,"method":"account/logout"}"#.utf8) + [10])
                        }
                    case 3 where operation == .logout:
                        guard result.state == "loggedOut" else { throw Self.unavailable }
                        answer = result
                        return nil
                    case 3 where operation == .login:
                        guard let url = result.verificationUrl, Self.accepts(url), let code = result.userCode,
                              !code.isEmpty, code.utf8.count <= 64, code.utf8.allSatisfy({ (32...126).contains($0) }) else {
                            throw RemoteCreateAgentError("Muse Code returned an invalid Meta sign-in challenge. Try again.")
                        }
                        challenge?(url, code)
                    default: throw Self.unsupported
                    }
                }
                // What remains arrived before anything queued above was written.
                if !outgoing.isEmpty { earlyBytes = buffer.count }
                return outgoing
            }, settle: operation == .login ? limits.loginSettle : operation == .logout ? limits.logoutSettle : limits.readSettle,
               strictExchange: true, settleCancellable: operation == .read)

            // The terminal frame can share a read with another frame, or the child
            // may flush more during graceful shutdown. Never accept a second answer.
            buffer.append(command.output.dropFirst(received))
            while let end = buffer.firstIndex(of: 10) {
                let trailing = try Frame.parse(buffer[..<end])
                guard trailing.jsonrpc == "2.0", trailing.id == nil,
                      trailing.method != "account/loginCompleted" else { throw Self.unsupported }
                buffer.removeSubrange(...end)
            }
            guard buffer.isEmpty else { throw Self.unsupported }
        } catch let error as RemoteCreateAgentError { throw error }
        catch is CancellationError { throw CancellationError() }
        catch BoundedCommand.Failure.timedOut where operation == .login {
            throw RemoteCreateAgentError("Meta sign-in timed out. Try signing in again.")
        }
        catch { throw Self.unavailable }
        guard let answer else { throw Self.unavailable }
        return answer
    }

    static func accepts(_ value: String) -> Bool { HostSignInProgress.museVerificationURL(value) != nil }
}

/// A failed Keychain read must not silently switch a paid API-key thread to a subscription.
struct MuseKey: Sendable {
    static let unavailable = RemoteCreateAgentError("Couldn’t access the Meta API key in the host’s Keychain. Unlock it and try again.")
    let enabled: Bool
    private let service: String

    init(home: URL) {
        let identifier = Bundle.main.bundleIdentifier ?? ""
        enabled = MuseAccounts.supportsApp(identifier)
        let root = home.standardizedFileURL.deletingLastPathComponent().resolvingSymlinksInPath()
        let digest = Data(SHA256.hash(data: Data(root.path.utf8))).base64EncodedString()
        service = "\(identifier).\(digest).muse"
    }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: "meta-api", kSecUseDataProtectionKeychain as String: false]
    }

    func read() throws -> String? {
        guard enabled else { return nil }
        var lookup = query
        lookup[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data, let value = String(data: data, encoding: .utf8), !value.isEmpty else {
            throw Self.unavailable
        }
        return value
    }

    func write(_ value: String?) throws {
        guard enabled else { throw Self.unavailable }
        guard let value else {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw Self.unavailable }
            return
        }
        let data = Data(value.utf8)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw Self.unavailable }
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrLabel as String] = "Shepherd · Meta API key"
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw Self.unavailable }
    }
}
