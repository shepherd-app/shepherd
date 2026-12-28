import Foundation
import ShepherdProtocol

/// Codex's one sign-in, kept in Shepherd's own `CODEX_HOME`. Every read and change is asked of a short-lived
/// `codex app-server`: Shepherd never opens the file Codex keeps it in, and takes no token from pi or `~/.codex`.
public struct CodexAccounts: Sendable {
    /// The rows: Codex keeps one login, a ChatGPT plan's or an API key's.
    public static let subscriptionRow = "openai"
    public static let keyRow = "openai-api"

    let home: URL
    private let executable: @Sendable () throws -> URL
    private let loginPath: @Sendable () -> String?
    private let inherited: @Sendable () -> [String: String]
    private let loginTimeout: TimeInterval

    public init(home: URL) {
        let discovery = CodexDiscovery.shared
        let allowed = MuseAccounts.supportsApp(Bundle.main.bundleIdentifier)
        self.init(home: home, executable: {
            // Test runners and standalone tools never touch a sign-in.
            guard allowed else { throw Self.unavailable }
            guard case .ready(_, let binary) = discovery.refresh() else {
                throw RemoteCreateAgentError(discovery.unavailableReason ?? Self.unavailable.message)
            }
            return binary
        }, loginPath: { discovery.loginPath }, inherited: { discovery.inherited() })
    }

    package init(home: URL, executable: @escaping @Sendable () throws -> URL,
                 loginPath: @escaping @Sendable () -> String? = { nil },
                 inherited: @escaping @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment },
                 loginTimeout: TimeInterval = 300) {
        self.home = home
        self.executable = executable
        self.loginPath = loginPath
        self.inherited = inherited
        self.loginTimeout = loginTimeout
    }

    package enum SignIn: Sendable {
        /// A code entered on any device.
        case code
        /// The host's own browser, which Codex answers on its loopback.
        case browser
    }

    /// Ends a sign-in under way: the loop sends `account/login/cancel` and stops.
    package final class Cancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        package init() {}
        package func cancel() { lock.withLock { cancelled = true } }
        package var isCancelled: Bool { lock.withLock { cancelled } }
    }

    static let unavailable = RemoteCreateAgentError("Couldn’t access Codex’s sign-in. Check Codex on the host and try again.")
    private static let signInFailed = RemoteCreateAgentError("ChatGPT sign-in didn’t finish. Try signing in again.")
    private static let noBrowser = RemoteCreateAgentError("Codex couldn’t start the browser sign-in. Use a code instead.")
    private static let badChallenge = RemoteCreateAgentError("Codex returned an invalid sign-in address. Try again.")
    private static let badKey = RemoteCreateAgentError("Codex didn’t accept that key. Check it and try again.")

    private enum Account: Equatable {
        case signedOut, chatgpt(plan: String?), apiKey, other
    }

    /// The account `account/read` answers with. The email beside the plan is read by nothing.
    private static func account(_ result: [String: Any]) -> Account {
        guard let account = result["account"] as? [String: Any] else { return .signedOut }
        return switch account["type"] as? String {
        case "chatgpt": .chatgpt(plan: account["planType"] as? String)
        case "apiKey": .apiKey
        default: .other
        }
    }

    static func hasSupportedAccount(_ result: [String: Any]) -> Bool {
        switch account(result) {
        case .chatgpt, .apiKey: true
        case .signedOut, .other: false
        }
    }

    private static func planName(_ plan: String?) -> String? {
        let names = ["free": "Free", "go": "Go", "plus": "Plus", "pro": "Pro", "team": "Team", "business": "Business",
                     "enterprise": "Enterprise", "edu": "Edu"]
        return plan.flatMap { names[$0] }.map { "ChatGPT " + $0 }
    }

    /// `account/rateLimits/read`'s two windows, as Muse's usage is shown.
    static func usage(_ result: [String: Any]) -> [HostUsageWindow] {
        guard let limits = result["rateLimits"] as? [String: Any] else { return [] }
        return ["primary", "secondary"].compactMap { key in
            guard let window = limits[key] as? [String: Any],
                  let used = (window["usedPercent"] as? NSNumber)?.doubleValue, used >= 0,
                  let minutes = (window["windowDurationMins"] as? NSNumber)?.intValue, minutes > 0 else { return nil }
            let name = if minutes == 10080 { "Week" }
                else if minutes.isMultiple(of: 1440) { "\(minutes / 1440)-day" }
                else if minutes.isMultiple(of: 60) { "\(minutes / 60)-hour" }
                else { "\(minutes)-minute" }
            return HostUsageWindow(name: name, usedPercent: used, resetsAt: (window["resetsAt"] as? NSNumber)?.doubleValue)
        }
    }

    package func inventory() -> [HostProviderStatus] {
        var subscription = HostProviderStatus(id: Self.subscriptionRow, name: "ChatGPT", badge: "Subscription", auth: .notSignedIn)
        var key = HostProviderStatus(id: Self.keyRow, name: "OpenAI", badge: "API key", auth: .notSignedIn)
        var found: Account?
        var usage: [HostUsageWindow] = []
        do {
            try converse(timeout: 20) { event in
                switch event {
                case .ready: return .ask("account/read", ["refreshToken": false])
                case .notification: return .wait
                case .answer(let result):
                    if found != nil {
                        usage = result.map(Self.usage) ?? []
                        return .done
                    }
                    guard let result else { throw Self.unavailable }
                    let account = Self.account(result)
                    found = account
                    if case .chatgpt = account { return .ask("account/rateLimits/read", nil) }
                    return .done
                }
            }
        } catch {
            // Usage that can't be read is left out; an account that can't be is said.
            if found == nil { subscription.problem = (error as? RemoteCreateAgentError)?.message ?? Self.unavailable.message }
        }
        switch found {
        case .chatgpt(let plan)?:
            subscription.auth = .signedIn
            subscription.detail = Self.planName(plan)
            if !usage.isEmpty {
                subscription.usage = usage
                subscription.usageObservedAt = Date().timeIntervalSince1970
            }
        case .apiKey?:
            key.auth = .apiKey
            key.detail = "Saved in Shepherd"
        case .signedOut?, .other?, nil:
            break
        }
        return [subscription, key]
    }

    /// Blocks until the person approves, the sign-in fails, `cancellation` is asked or the time runs out.
    package func login(_ flow: SignIn, cancellation: Cancellation = Cancellation(),
                       challenge: @escaping @Sendable (_ address: String, _ code: String?) -> Void) throws {
        var loginID: String?
        try converse(timeout: loginTimeout, cancellation: cancellation,
                     cancelling: { loginID.map { ("account/login/cancel", ["loginId": $0 as Any]) } }) { event in
            switch event {
            case .ready:
                return .ask("account/login/start", ["type": flow == .code ? "chatgptDeviceCode" : "chatgpt"])
            case .answer(let result):
                guard let result, let id = result["loginId"] as? String, !id.isEmpty else {
                    throw flow == .browser ? Self.noBrowser : Self.signInFailed
                }
                loginID = id
                guard let address = result[flow == .code ? "verificationUrl" : "authUrl"] as? String,
                      HostSignInProgress.codexVerificationURL(address) != nil else { throw Self.badChallenge }
                var code: String?
                if flow == .code {
                    guard let value = result["userCode"] as? String, !value.isEmpty, value.utf8.count <= 64,
                          value.utf8.allSatisfy({ (32...126).contains($0) }) else { throw Self.badChallenge }
                    code = value
                }
                challenge(address, code)
                return .wait
            case .notification(let method, let params):
                // Another login's notification is not this one's.
                guard method == "account/login/completed", let loginID, params["loginId"] as? String == loginID else { return .wait }
                guard params["success"] as? Bool == true else { throw Self.signInFailed }
                return .done
            }
        }
    }

    /// The key goes out in this one request, on Codex's stdin.
    package func saveKey(_ value: String) throws {
        let key = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key.utf8.count <= 8192, !key.hasPrefix("$"), key.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw RemoteCreateAgentError("Enter an OpenAI API key, not a variable or a value containing spaces.")
        }
        try converse(timeout: 30) { event in
            switch event {
            case .ready: return .ask("account/login/start", ["type": "apiKey", "apiKey": key])
            case .notification: return .wait
            case .answer(let result):
                guard result?["type"] as? String == "apiKey" else { throw Self.badKey }
                return .done
            }
        }
    }

    /// Signs out `row`'s kind of login; the other kind is left as it is.
    package func signOut(_ row: String) throws {
        var asked = false
        try converse(timeout: 30) { event in
            switch event {
            case .ready: return .ask("account/read", ["refreshToken": false])
            case .notification: return .wait
            case .answer(let result):
                guard let result else { throw Self.unavailable }
                if asked { return .done }
                switch Self.account(result) {
                case .chatgpt where row == Self.subscriptionRow, .apiKey where row == Self.keyRow:
                    asked = true
                    return .ask("account/logout", nil)
                default:
                    return .done
                }
            }
        }
    }

    private enum Event {
        case ready
        /// The last request's result; nil when Codex refused it. Its words are never kept.
        case answer([String: Any]?)
        case notification(String, [String: Any])
    }

    private enum Step {
        case ask(String, [String: Any]?)
        case wait, done
    }

    /// One `codex app-server`, asked one request at a time after the handshake: `next` hears each event and says what to
    /// ask, until it is done. Blocks, and leaves no process behind.
    private func converse(timeout: TimeInterval, cancellation: Cancellation? = nil,
                          cancelling: @escaping () -> (String, [String: Any])? = { nil },
                          next: @escaping (Event) throws -> Step) throws {
        func line(_ frame: [String: Any]) throws -> Data {
            var data = try JSONSerialization.data(withJSONObject: frame, options: .withoutEscapingSlashes)
            data.append(10)
            return data
        }
        do {
            let binary = try executable()
            try CodexHarness.makeHome(home)
            let environment = CodexHarness.processEnvironment(inherited: inherited(), loginPath: loginPath(), home: home)
            let hello = try line(["id": 1, "method": "initialize", "params": [
                "clientInfo": ["name": "shepherd", "title": "Shepherd", "version": "1"],
                "capabilities": ["experimentalApi": false, "requestAttestation": false],
            ] as [String: Any]])
            var pending = Data(), asked = 1, finished = false
            var cancelID: Int?, cancelBy: ContinuousClock.Instant?
            let deadline = ContinuousClock.now + .seconds(timeout)
            _ = try BoundedCommand.run([binary.path] + CodexConfiguration.serviceArguments,
                directory: home, directoryFD: nil, environment: environment, input: hello,
                timeout: timeout, outputLimit: 1 << 20,
                exchange: { chunk in
                    pending.append(chunk)
                    guard pending.count <= 1 << 20 else { throw Self.unavailable }
                    var reply = Data()
                    while let end = pending.firstIndex(of: 10) {
                        let data = Data(pending[..<end])
                        pending.removeSubrange(...end)
                        guard let frame = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { continue }
                        let step: Step
                        if let method = frame["method"] as? String {
                            // A request of Codex's own has an id; an account conversation answers none.
                            guard frame["id"] == nil else { continue }
                            step = try next(.notification(method, frame["params"] as? [String: Any] ?? [:]))
                        } else if let id = frame["id"] as? Int, id == cancelID {
                            throw CancellationError()
                        } else if frame["id"] as? Int == asked {
                            if asked == 1 {
                                guard frame["result"] is [String: Any] else { throw Self.unavailable }
                                reply.append(try line(["method": "initialized"]))
                                step = try next(.ready)
                            } else {
                                step = try next(.answer(frame["result"] as? [String: Any]))
                            }
                        } else {
                            continue
                        }
                        switch step {
                        case .wait: break
                        case .done:
                            finished = true
                            return nil
                        case .ask(let method, let params):
                            asked += 1
                            var request: [String: Any] = ["id": asked, "method": method]
                            if let params { request["params"] = params }
                            reply.append(try line(request))
                        }
                    }
                    return reply
                },
                // Polled by the loop whether or not Codex says anything, so it keeps the time and hears a cancel.
                streamInput: {
                    let now = ContinuousClock.now
                    if cancellation?.isCancelled == true {
                        let limit = cancelBy ?? now + .seconds(2)
                        cancelBy = limit
                        guard now < limit else { throw CancellationError() }
                        guard cancelID == nil, let (method, params) = cancelling() else { return Data() }
                        asked += 1
                        cancelID = asked
                        return try line(["id": asked, "method": method, "params": params])
                    }
                    guard now < deadline else { throw Self.unavailable }
                    return Data()
                })
            guard finished else { throw Self.unavailable }
        } catch let error as RemoteCreateAgentError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Self.unavailable
        }
    }
}
