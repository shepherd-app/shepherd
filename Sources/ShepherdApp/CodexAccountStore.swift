import Foundation
import ShepherdProtocol
import ShepherdSessions

/// Changes to the host's one Codex login, one at a time, its sign-ins in the host's bounded registry. Only the
/// client that started a sign-in sees its page and code.
@MainActor
final class CodexAccountStore {
    private let accounts: CodexAccounts
    private(set) var pending = false
    var didChange: () -> Void = {}
    private var signingIn: (cancellation: CodexAccounts.Cancellation, task: Task<Void, Never>)?

    init(accounts: CodexAccounts) { self.accounts = accounts }

    static func app() -> CodexAccountStore {
        let home = ShepherdPaths.supportDirectory().appendingPathComponent("codex", isDirectory: true)
        return CodexAccountStore(accounts: CodexAccounts(home: home))
    }

    func inventory() async -> [HostProviderStatus] {
        await Task.detached(priority: .userInitiated) { [accounts] in accounts.inventory() }.value
    }

    func perform(_ action: HarnessAccountAction, provider: String, runs: RemoteSignIns) async throws -> RemoteHostConfigResult {
        // A sign-in just cancelled ("Use a code instead", Try again) is still ending its process.
        if let signingIn, signingIn.cancellation.isCancelled { await signingIn.task.value }
        guard !pending else { throw RemoteCreateAgentError("Finish the current Codex account change first.") }
        if provider == CodexAccounts.subscriptionRow, action.startsSignIn {
            return .signIn(try signIn(action == .signInInBrowser ? .browser : .code, runs: runs))
        }
        pending = true
        defer { pending = false }
        try await Task.detached(priority: .userInitiated) { [accounts] in
            switch (provider, action) {
            case (CodexAccounts.subscriptionRow, .signOut), (CodexAccounts.keyRow, .signOut): try accounts.signOut(provider)
            case (CodexAccounts.keyRow, .saveKey(let key)): try accounts.saveKey(key)
            default: throw RemoteCreateAgentError("Unknown Codex account action.")
            }
        }.value
        didChange()
        return .providers(await inventory())
    }

    private func signIn(_ flow: CodexAccounts.SignIn, runs: RemoteSignIns) throws -> HostSignInProgress {
        let run = try runs.begin(key: "codex:" + CodexAccounts.subscriptionRow, name: "ChatGPT")
        let cancellation = CodexAccounts.Cancellation()
        pending = true
        let worker = Task.detached(priority: .userInitiated) { [accounts, weak run] in
            try accounts.login(flow, cancellation: cancellation) { [weak run] address, code in
                Task { @MainActor in
                    guard let run, run.isLive else { return }
                    run.progress = HostSignInProgress(id: run.progress.id, phase: .waiting, name: "ChatGPT",
                                                     authorizationURL: address, deviceCode: code)
                }
            }
        }
        let task = Task { [weak self, weak run] in
            var failure: String?
            do {
                try await worker.value
            } catch {
                failure = (error as? RemoteCreateAgentError)?.message ?? "ChatGPT sign-in didn’t finish. Try signing in again."
            }
            self?.pending = false
            self?.signingIn = nil
            guard !cancellation.isCancelled else { return }
            if let run {
                run.progress = HostSignInProgress(id: run.progress.id, phase: failure == nil ? .done : .failed,
                                                  name: "ChatGPT", message: failure)
            }
            if failure == nil { self?.didChange() }
        }
        signingIn = (cancellation, task)
        run.cancel = { cancellation.cancel() }
        return run.progress
    }
}
