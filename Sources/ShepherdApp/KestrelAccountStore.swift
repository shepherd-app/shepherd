import Foundation
#if SHEPHERD_MANAGED_ENGINES
import ShepherdKestrelBridge
#else
import KestrelRPC
#endif
import ShepherdProtocol
import ShepherdRemote
import ShepherdSessions

/// Credentials stay on the host. Only provider status and an active browser challenge can cross the wire.
@MainActor
final class KestrelAccountStore {
    struct Login: Sendable {
        let id: String
        let name: String
        let status: @Sendable () async throws -> String?
        let start: @Sendable (AsyncStream<String>, @escaping @MainActor @Sendable (URL) -> Bool) async throws -> Void
        let logout: @Sendable () async throws -> Void
    }

    nonisolated private static let keys = [
        ("anthropic", "Anthropic", "ANTHROPIC_API_KEY"), ("deepseek", "DeepSeek", "DEEPSEEK_API_KEY"),
        ("kimi", "Kimi", "KIMI_API_KEY"), ("openai-api", "OpenAI", "OPENAI_API_KEY"),
        ("opencode-go", "OpenCode Go", "OPENCODE_API_KEY")
    ]
    private let secrets: any MCPSecretStore
    private let logins: [Login]
    private let environment: [String: String]
    private let validate: @Sendable (String, String) async throws -> Void
    private(set) var pending: Set<String> = []
    var didChange: () -> Void = {}
    /// An API key was saved or removed, by Kestrel's provider id: engines already running still hold the old one.
    var keyChanged: (String) -> Void = { _ in }
    /// Kestrel's providers whose sign-in or key a Kestrel thread's turn was refused with (`noteTurnError`), until it is
    /// signed in or saved again: the page says so beside it, as Settings ▸ Pi ▸ Sign-in does for pi's.
    private(set) var refused: Set<String> = []

    /// A Kestrel thread's turn failed: when the provider refused its sign-in or key, its row on Settings ▸ Kestrel says so.
    /// `provider` is Kestrel's id (`KestrelLaunch.kestrelProvider`).
    func noteTurnError(_ message: String, provider: String?) {
        guard let provider, SignInFailure.matches(message) || NativeTurnError(text: message).kind == .auth else { return }
        refused.insert(provider)
    }

    init(secrets: any MCPSecretStore, logins: [Login], environment: [String: String],
         validate: @escaping @Sendable (String, String) async throws -> Void) {
        self.secrets = secrets
        self.logins = logins
        self.environment = environment
        self.validate = validate
    }

    nonisolated static func keychain() -> any MCPSecretStore {
        guard let id = Bundle.main.bundleIdentifier, id.hasPrefix("com.bailycase.shepherd") else { return InMemorySecretStore() }
        #if SHEPHERD_MANAGED_ENGINES
        guard id == "com.bailycase.shepherd.dev" else { return InMemorySecretStore() }
        return KeychainSecretStore(service: KestrelBridge.service(home: KestrelEngine.appHome))
        #else
        return KeychainSecretStore(service: id + ".kestrel")
        #endif
    }

    /// Called inside the engine process, not in its parent. Do not put secrets in the launch line,
    /// inherited environment, or the input of an MCP tool process.
    nonisolated static func engineKeys(arguments: [String], store: any MCPSecretStore, visionModel: String? = nil) -> [String: String] {
        #if SHEPHERD_MANAGED_ENGINES
        let providers = KestrelBridge.keyProviders(arguments: arguments, visionModel: visionModel)
        #else
        var providers: Set<String> = []
        if arguments == ["--list-models"] {
            providers = Set(keys.map(\.0))
        } else if let index = arguments.firstIndex(of: "--provider"), index + 1 < arguments.count,
                  !arguments.contains("--base-url"), !arguments.contains("--api-key") {
            providers.insert(arguments[index + 1])
            // The selected reader can use a different account, even if a switch to a blind model
            // happens only later in this process. Never resolve Pi's selection in Kestrel's store.
            if let visionModel, visionModel.hasPrefix("kestrel:"),
               let reader = try? KestrelLaunch.model(String(visionModel.dropFirst("kestrel:".count))) {
                providers.insert(reader.provider)
            }
            providers.formIntersection(keys.map(\.0))
        } else { return [:] }
        #endif
        var result: [String: String] = [:]
        for id in providers { result[id] = store.value(for: id) }
        return result
    }

    static func app() -> KestrelAccountStore {
        guard Bundle.main.bundleIdentifier?.hasPrefix("com.bailycase.shepherd") == true else {
            return KestrelAccountStore(secrets: InMemorySecretStore(), logins: [], environment: [:]) { _, _ in
                throw RemoteCreateAgentError("No account provider installed.")
            }
        }
        #if SHEPHERD_MANAGED_ENGINES
        func login(_ id: String, _ name: String) -> Login {
            Login(id: id, name: name, status: { try await account(.status(id)) }, start: { callback, open in
                _ = try await account(.signIn(id), callbacks: callback, open: open)
            }, logout: { _ = try await account(.signOut(id)) })
        }
        var logins = [login("openai", "OpenAI")]
        // As in Kestrel 0.1.16, but never discover gcloud in the user's own home.
        if ["/opt/homebrew/bin/gcloud", "/usr/local/bin/gcloud"].contains(where: FileManager.default.isExecutableFile) {
            logins.append(login("gemini", "Google Cloud"))
        }
        return KestrelAccountStore(secrets: keychain(), logins: logins, environment: [:]) {
            _ = try await account(.validate($1, key: $0))
        }
        #else
        let chatGPT = Login(id: "openai", name: "OpenAI", status: { try await KestrelAccounts.chatGPTEmail() }, start: { callback, open in
            _ = try await KestrelAccounts.signInChatGPT(openBrowser: open, callback: callback)
        }, logout: { try await KestrelAccounts.signOutChatGPT() })
        var logins = [chatGPT]
        if KestrelAccounts.googleCloudCLIInstalled {
            logins.append(Login(id: "gemini", name: "Google Cloud", status: { try await KestrelAccounts.googleCloudEmail() },
                                start: { _, open in _ = try await KestrelAccounts.signInGoogleCloud(openBrowser: open) },
                                logout: { try await KestrelAccounts.signOutGoogleCloud() }))
        }
        return KestrelAccountStore(secrets: keychain(), logins: logins, environment: ProcessInfo.processInfo.environment) {
            try await KestrelAccounts.validateKey($0, provider: $1)
        }
        #endif
    }

    #if SHEPHERD_MANAGED_ENGINES
    nonisolated private static func account(_ request: KestrelBridge.Request, callbacks: AsyncStream<String>? = nil,
                                             open: (@MainActor @Sendable (URL) -> Bool)? = nil) async throws -> String? {
        let root = ShepherdPaths.supportDirectory().appendingPathComponent("harnesses", isDirectory: true)
        guard Bundle.main.bundleIdentifier == "com.bailycase.shepherd.dev",
              let active = HarnessRuntimeStore(root: root).active("kestrel") else {
            throw RemoteCreateAgentError("Install Kestrel first.")
        }
        return try await KestrelBridge.call(request, executable: active.appendingPathComponent("Helpers/kestrel"),
                                            home: KestrelEngine.appHome, callbacks: callbacks, open: open)
    }
    #endif

    func inventory() async -> [HostProviderStatus] {
        var rows: [HostProviderStatus] = []
        for login in logins {
            do {
                let account = try await login.status()
                let refused = account != nil && self.refused.contains(login.id)
                rows.append(.init(id: login.id, name: login.name, badge: "Subscription", auth: account == nil ? .notSignedIn : refused ? .expired : .signedIn,
                                  detail: login.id == "openai" ? account.map { $0 == "ChatGPT" ? $0 : "ChatGPT · \($0)" } : account,
                                  problem: refused ? "A Kestrel thread’s sign-in expired or was revoked. Sign in again." : nil))
            } catch {
                // A helper launch or read failure isn't a successful check that found no sign-in.
                rows.append(.init(id: login.id, name: login.name, badge: "Subscription", auth: .expired,
                                  detail: "Account unavailable", problem: "Couldn’t read this account."))
            }
        }
        let saved = await Task.detached { [secrets] in Set(secrets.accounts(withPrefix: "")) }.value
        for (id, name, variable) in Self.keys {
            let fromShell = !(environment[variable] ?? "").isEmpty
            let auth: HostProviderStatus.Auth = saved.contains(id) ? .apiKey : fromShell ? .environment : .notSignedIn
            rows.append(.init(id: id, name: name, badge: "API key", auth: auth,
                              detail: auth == .apiKey ? "Key saved in Kestrel" : fromShell ? variable : nil,
                              problem: auth != .notSignedIn && refused.contains(id) ? "A Kestrel thread’s request was refused with this key. Check it." : nil))
        }
        return rows
    }

    func perform(_ action: HarnessAccountAction, provider: String, runs: RemoteSignIns) async throws -> RemoteHostConfigResult {
        guard pending.insert(provider).inserted else { throw RemoteCreateAgentError("Finish the current account change first.") }
        var interactive = false
        defer { if !interactive { pending.remove(provider) } }
        let login = logins.first { $0.id == provider }
        let knownKey = Self.keys.contains { $0.0 == provider }
        switch action {
        case .signIn:
            guard let login else { throw RemoteCreateAgentError("Unknown sign-in.") }
            let run = try runs.begin(key: "kestrel:" + provider, name: login.name)
            interactive = true
            let (stream, callback) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let task = Task { @MainActor [weak run] in
                defer { pending.remove(provider); callback.finish() }
                do {
                    try await login.start(stream) { [weak run] url in
                        guard let run, run.isLive, !Task.isCancelled, url.scheme == "https" else { return false }
                        run.progress.phase = .waiting
                        run.progress.authorizationURL = url.absoluteString
                        run.progress.wantsCode = login.id == "openai" || login.id == "gemini"
                        return true
                    }
                    refused.remove(provider)
                    didChange()
                    guard let run, !Task.isCancelled else { return }
                    run.progress = .init(id: run.progress.id, phase: .done, name: login.name)
                } catch {
                    guard let run, !Task.isCancelled else { return }
                    run.progress = .init(id: run.progress.id, phase: .failed, name: login.name, message: (error as? KestrelAccountError)?.message ?? "Couldn’t sign in to \(login.name). Try again.")
                }
            }
            run.complete = { [weak run] answer in
                guard let run, run.progress.wantsCode else { throw RemoteCreateAgentError("This sign-in isn't waiting for a code.") }
                if login.id == "gemini" {
                    // gcloud owns its own loopback listener on the host. A browser on a phone
                    // can't reach that listener, so relay only this attempt's exact callback.
                    guard let authorization = run.progress.authorizationURL.flatMap(URL.init(string:)),
                          let address = RemoteSignIns.callback(answer, for: authorization) else {
                        throw RemoteCreateAgentError("Paste the complete address from this Google sign-in.")
                    }
                    var request = URLRequest(url: address, timeoutInterval: 10)
                    request.httpShouldHandleCookies = false
                    let session = URLSession(configuration: .ephemeral, delegate: NoRedirectDelegate(), delegateQueue: nil)
                    defer { session.invalidateAndCancel() }
                    do { _ = try await session.data(for: request) }
                    catch { throw RemoteCreateAgentError("Couldn’t reach Google Cloud CLI on this Mac.") }
                } else {
                    callback.yield(answer)
                }
            }
            run.cancel = { task.cancel(); callback.finish() }
            return .signIn(run.progress)
        case .signOut where !knownKey:
            guard let login else { throw RemoteCreateAgentError("Unknown sign-in.") }
            do { try await login.logout() } catch { throw RemoteCreateAgentError("Couldn’t sign out of Kestrel. Try again.") }
        case .saveKey(let key) where knownKey:
            let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, value.utf8.count <= 8192, !value.contains(where: \.isWhitespace) else {
                throw RemoteCreateAgentError("Enter a valid API key.")
            }
            do { try await validate(value, provider) } catch { throw RemoteCreateAgentError("Couldn’t verify this API key. Check the key and your connection.") }
            try Task.checkCancellation()
            do { try await Task.detached { [secrets] in try secrets.set(value, for: provider) }.value }
            catch { throw RemoteCreateAgentError("Couldn’t save this key to the Mac’s Keychain.") }
            refused.remove(provider)
            keyChanged(provider)
        case .signOut where knownKey:
            let removed = await Task.detached { [secrets] in
                secrets.remove(provider)
                return !secrets.accounts(withPrefix: provider).contains(provider)
            }.value
            guard removed else { throw RemoteCreateAgentError("Couldn’t remove this key from the Mac’s Keychain.") }
            keyChanged(provider)
        default: throw RemoteCreateAgentError("Kestrel doesn’t support this account action.")
        }
        didChange()
        return .providers(await inventory())
    }
}

final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
