import Foundation
import ShepherdProtocol
import ShepherdSessions

/// The host's answer to Settings ▸ Antigravity: its one row, another look at it, and agy's own sign-in, one at a time.
@MainActor
final class AntigravityAccountStore {
    private let account: AntigravityAccount
    private var last: HostProviderStatus?
    private var signingIn: (attempt: AntigravityAccount.Attempt, task: Task<Void, Never>)?
    var didChange: () -> Void = {}
    /// The limits alone changed: nothing about the models did.
    var usageDidChange: () -> Void = {}

    init(account: AntigravityAccount) { self.account = account }

    static func app() -> AntigravityAccountStore {
        let home = ShepherdPaths.supportDirectory().appendingPathComponent("antigravity", isDirectory: true)
        return AntigravityAccountStore(account: AntigravityAccount(home: home))
    }

    func inventory() async -> [HostProviderStatus] { [await read(force: false)] }

    func perform(_ action: HarnessAccountAction, provider: String, runs: RemoteSignIns) async throws -> RemoteHostConfigResult {
        guard provider == AntigravityAccount.provider, action == .check || action.startsSignIn else {
            throw RemoteCreateAgentError("Antigravity doesn’t support this account action.")
        }
        guard action.startsSignIn else { return .providers([await read(force: true)]) }
        // The newest sign-in wins: the client that began the last one may be gone, with no way to cancel it.
        while let current = signingIn {
            current.attempt.cancel()
            await current.task.value
        }
        return .signIn(try signIn(action == .signInInBrowser ? .browser : .code, runs: runs))
    }

    private func signIn(_ flow: AntigravityAccount.SignIn, runs: RemoteSignIns) throws -> HostSignInProgress {
        let name = "Google"
        let run = try runs.begin(key: "antigravity:" + AntigravityAccount.provider, name: name)
        let id = run.progress.id
        let attempt = AntigravityAccount.Attempt()
        let worker = Task.detached(priority: .userInitiated) { [account, weak run] in
            try account.login(flow, attempt: attempt) { [weak run] address in
                Task { @MainActor in
                    guard let run, run.isLive else { return }
                    var progress = HostSignInProgress(id: id, phase: .waiting, name: name, authorizationURL: address)
                    if flow == .code {
                        let prompt = UUID().uuidString
                        run.promptID = prompt
                        progress.prompt = .init(id: prompt, kind: .manualCode,
                                                message: "Approve Antigravity in your browser, then paste the code Google’s page shows.",
                                                placeholder: "Google sign-in code")
                    }
                    run.progress = progress
                }
            }
        }
        let task = Task { [weak self, weak run] in
            var failure: String?
            do {
                try await worker.value
            } catch {
                failure = (error as? RemoteCreateAgentError)?.message ?? AntigravityAccount.signInFailed.message
            }
            if failure == nil { _ = await self?.read(force: true) }
            self?.signingIn = nil
            guard !attempt.isCancelled, let run else { return }
            run.progress = HostSignInProgress(id: id, phase: failure == nil ? .done : .failed, name: name, message: failure)
        }
        signingIn = (attempt, task)
        run.complete = { [weak run] answer in
            let code = answer.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let run, run.promptID != nil, !code.isEmpty, code.utf8.allSatisfy({ (33...126).contains($0) }) else {
                throw RemoteCreateAgentError("Enter the code from this Google sign-in.")
            }
            run.promptID = nil
            run.progress = HostSignInProgress(id: id, phase: .waiting, name: name, authorizationURL: run.progress.authorizationURL,
                                              message: "Antigravity is confirming the sign-in.")
            attempt.send(code)
        }
        run.cancel = { attempt.cancel() }
        return run.progress
    }

    /// Says accounts changed when the answer did, or when the person asked to look again. The row carries the limits
    /// last heard; agy is asked for newer ones behind it.
    private func read(force: Bool) async -> HostProviderStatus {
        let account = account
        let row = await Task.detached(priority: .userInitiated) { account.read(force: force) }.value
        var accountRow = row
        accountRow.usage = nil
        accountRow.usageObservedAt = nil
        let changed = last.map { $0 != accountRow } ?? false
        last = accountRow
        if force || changed {
            await Task.detached(priority: .userInitiated) { account.forgetModels() }.value
            didChange()
        }
        if row.auth == .signedIn { refreshUsage() }
        return row
    }

    private func refreshUsage() {
        let account = account
        Task { [weak self] in
            if await Task.detached(priority: .utility, operation: { account.refreshUsage() }).value { self?.usageDidChange() }
        }
    }
}
