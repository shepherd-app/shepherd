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
    private var signingIn: (cancellation: CodexAccounts.Cancellation, run: RemoteSignIns.Run, task: Task<Void, Never>)?

    init(accounts: CodexAccounts) { self.accounts = accounts }

    static func app() -> CodexAccountStore {
        let home = ShepherdPaths.supportDirectory().appendingPathComponent("codex", isDirectory: true)
        return CodexAccountStore(accounts: CodexAccounts(home: home))
    }

    func inventory() async -> [HostProviderStatus] {
        await Task.detached(priority: .userInitiated) { [accounts] in accounts.inventory() }.value
    }

    func perform(_ action: HarnessAccountAction, provider: String, runs: RemoteSignIns) async throws -> RemoteHostConfigResult {
        // Checked first, so a request that means nothing can't end a sign-in.
        switch (provider, action) {
        case (CodexAccounts.subscriptionRow, _) where action.startsSignIn,
             (CodexAccounts.subscriptionRow, .signOut), (CodexAccounts.keyRow, .signOut), (CodexAccounts.keyRow, .saveKey): break
        default: throw RemoteCreateAgentError("Unknown Codex account action.")
        }
        // The newest change wins: the client that began a sign-in may be gone, with no way to cancel it. One just
        // cancelled ("Use a code instead", Try again) is still ending its process.
        while let current = signingIn {
            current.cancellation.cancel()
            // Its client, if it is still there, is told rather than left waiting.
            if current.run.isLive {
                var ended = current.run.progress
                ended.phase = .failed
                ended.message = "Another Codex account change replaced this sign-in."
                current.run.progress = ended
            }
            await current.task.value
        }
        guard !pending else { throw RemoteCreateAgentError("Finish the current Codex account change first.") }
        if action.startsSignIn {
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
        signingIn = (cancellation, run, task)
        run.cancel = { cancellation.cancel() }
        return run.progress
    }
}
