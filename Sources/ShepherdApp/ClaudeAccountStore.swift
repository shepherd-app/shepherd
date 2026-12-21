import Foundation
import ShepherdProtocol
import ShepherdSessions

/// Resolves the active managed runtime afresh after install/update. No PATH or personal
/// installation fallback, including when the host is serving a paired client.
@MainActor
final class ClaudeAccountStore {
    private let resolve: () -> ClaudeAccount?
    private let validate: @Sendable (String) async throws -> Void
    private(set) var pending = false
    var didChange: () -> Void = {}

    init(resolve: @escaping () -> ClaudeAccount?, validate: @escaping @Sendable (String) async throws -> Void) {
        self.resolve = resolve
        self.validate = validate
    }

    static func app() -> ClaudeAccountStore {
        ClaudeAccountStore(resolve: {
            guard Bundle.main.bundleIdentifier?.hasPrefix("com.bailycase.shepherd") == true else { return nil }
            let support = ShepherdPaths.supportDirectory()
            let runtimes = HarnessRuntimeStore(root: support.appendingPathComponent("harnesses", isDirectory: true))
            guard let active = runtimes.active("claude") else { return nil }
            return ClaudeAccount(executable: active.appendingPathComponent("claude"),
                                 root: support.appendingPathComponent("ClaudeCode", isDirectory: true))
        }, validate: { value in
            var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/models?limit=1")!, timeoutInterval: 15)
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            request.setValue(value, forHTTPHeaderField: "x-api-key")
            request.httpShouldHandleCookies = false
            let session = URLSession(configuration: .ephemeral, delegate: NoRedirectDelegate(), delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            let (_, response) = try await session.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        })
    }

    func inventory() async -> [HostProviderStatus] {
        let account = resolve()
        let (signedIn, saved) = await Task.detached {
            (try? account?.subscriptionSignedIn(), try? account?.hasKey())
        }.value
        let install = "Install Claude Code first."
        var providers: [HostProviderStatus] = [
            .init(id: "subscription", name: "Claude", badge: "Subscription",
                  auth: signedIn == true ? .signedIn : signedIn == nil && account != nil ? .expired : .notSignedIn,
                  detail: signedIn == true && saved == true ? "Remove the API key to use your subscription." : nil,
                  problem: account == nil ? install : signedIn == nil ? "Couldn’t check the Claude Code sign-in." : nil),
            .init(id: "api-key", name: "Anthropic", badge: "API key", auth: saved == true ? .apiKey : .notSignedIn,
                  detail: "A saved API key takes precedence over your subscription.",
                  problem: account == nil ? install : saved == nil ? "Couldn’t read the Mac’s Keychain." : nil)
        ]
        if signedIn == true, saved == false, let usage = await Task.detached(operation: { account?.subscriptionUsage() }).value,
           !usage.windows.isEmpty {
            providers[0].usage = usage.windows
            providers[0].usageObservedAt = usage.observedAt
        }
        return providers
    }

    func perform(_ action: HarnessAccountAction, provider: String, runs: RemoteSignIns) async throws -> RemoteHostConfigResult {
        guard let account = resolve() else { throw RemoteCreateAgentError("Install Claude Code first.") }
        guard !pending else { throw RemoteCreateAgentError("Finish the current account change first.") }
        pending = true
        var interactive = false
        defer { if !interactive { pending = false } }
        switch (provider, action) {
        case ("subscription", .signIn):
            let name = "Claude Code"
            let run = try runs.begin(key: "claude:subscription", name: name)
            interactive = true
            let (stream, answers) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let task = Task { @MainActor [weak run] in
                defer { pending = false; answers.finish() }
                do {
                    try await account.login(answers: stream) { [weak run] url in
                        guard let run, run.isLive, !Task.isCancelled else { return false }
                        run.progress.phase = .waiting
                        run.progress.authorizationURL = url.absoluteString
                        run.progress.wantsCode = true
                        return true
                    }
                    didChange()
                    guard let run, !Task.isCancelled else { return }
                    run.progress = .init(id: run.progress.id, phase: .done, name: name)
                } catch {
                    guard let run, !Task.isCancelled else { return }
                    run.progress = .init(id: run.progress.id, phase: .failed, name: name,
                                         message: "Couldn’t sign in to Claude Code. Try again.")
                }
            }
            run.complete = { [weak run] answer in
                guard run?.progress.wantsCode == true, !answer.isEmpty, !answer.contains(where: \.isWhitespace) else {
                    throw RemoteCreateAgentError("Enter the code from this Claude sign-in.")
                }
                answers.yield(answer)
            }
            run.cancel = { task.cancel(); answers.finish() }
            return .signIn(run.progress)
        case ("subscription", .signOut):
            do { try await Task.detached { try account.logout() }.value }
            catch { throw RemoteCreateAgentError("Couldn’t sign out of Claude Code. Try again.") }
        case ("api-key", .saveKey(let key)):
            let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, value.utf8.count <= 8192, value.utf8.allSatisfy({ (33...126).contains($0) }) else {
                throw RemoteCreateAgentError("Enter a valid Anthropic API key.")
            }
            do { try await validate(value) }
            catch { throw RemoteCreateAgentError("Couldn’t verify this API key. Check the key and your connection.") }
            try Task.checkCancellation()
            do { try await Task.detached { try account.saveKey(value) }.value }
            catch { throw RemoteCreateAgentError("Couldn’t save this key to the Mac’s Keychain.") }
        case ("api-key", .signOut):
            do { try await Task.detached { try account.saveKey(nil) }.value }
            catch { throw RemoteCreateAgentError("Couldn’t remove this key from the Mac’s Keychain.") }
        default: throw RemoteCreateAgentError("Claude Code doesn’t support this account action.")
        }
        didChange()
        return .providers(await inventory())
    }
}
