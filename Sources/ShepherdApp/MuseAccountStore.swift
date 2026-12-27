import Foundation
import ShepherdProtocol
import ShepherdSessions

/// Serialize changes to the host's shared Muse login and use the existing, bounded
/// host sign-in registry. Only the initiating client receives the device challenge.
///
/// One Muse account process at a time: equal reads share one process, a change waits for the
/// read in flight (never killing it), and a read that began before a change is not an answer.
@MainActor
final class MuseAccountStore {
    private let accounts: MuseAccounts
    private(set) var pending = false
    var didChange: () -> Void = {}
    /// Moves whenever a change starts or ends. A read begun under another value is stale.
    private var epoch = 0
    private var reading: (epoch: Int, task: Task<[HostProviderStatus], Never>)?
    /// The account as read just before a sign-in began: the answer while it waits for the person.
    private var beforeSignIn: [HostProviderStatus]?
    private var waiting: [CheckedContinuation<Void, Never>] = []

    @MainActor private final class SignIn {
        var cancelled = false
        var worker: Task<Void, Error>?
    }

    init(accounts: MuseAccounts) { self.accounts = accounts }

    static func app() -> MuseAccountStore {
        let home = ShepherdPaths.supportDirectory().appendingPathComponent("muse", isDirectory: true)
        return MuseAccountStore(accounts: MuseAccounts(home: home))
    }

    func inventory() async -> [HostProviderStatus] {
        while true {
            if pending {
                if let beforeSignIn { return beforeSignIn }
                await withCheckedContinuation { waiting.append($0) }
                continue
            }
            let started = epoch
            let rows = await read()
            if started == epoch, !pending { return rows }
        }
    }

    private func read() async -> [HostProviderStatus] {
        let task: Task<[HostProviderStatus], Never>
        if let reading, reading.epoch == epoch {
            task = reading.task
        } else {
            task = Task.detached(priority: .userInitiated) { [accounts] in accounts.inventory() }
            reading = (epoch, task)
        }
        let rows = await task.value
        if reading?.task == task { reading = nil }
        return rows
    }

    /// Fence first, then let the read in flight finish, so no two Muse account processes overlap.
    private func begin(signIn: Bool) async {
        pending = true
        epoch += 1
        var rows: [HostProviderStatus]?
        if let reading {
            rows = await reading.task.value
            if self.reading?.task == reading.task { self.reading = nil }
        }
        guard signIn else { return }
        if rows == nil { rows = await read() }
        beforeSignIn = rows
        wake() // Readers get the answer from before the sign-in now, not once the person has approved it.
    }

    private func wake() {
        let resumed = waiting
        waiting = []
        for continuation in resumed { continuation.resume() }
    }

    private func end() {
        epoch += 1
        beforeSignIn = nil
        pending = false
        wake()
    }

    func perform(_ action: HarnessAccountAction, provider: String, runs: RemoteSignIns) async throws -> RemoteHostConfigResult {
        guard !pending else { throw RemoteCreateAgentError("Finish the current Muse Code account change first.") }
        if case ("meta", .signIn) = (provider, action) {
            let run = try runs.begin(key: "muse:meta", name: "Meta")
            pending = true
            let signIn = SignIn()
            run.cancel = {
                signIn.cancelled = true
                signIn.worker?.cancel()
            }
            Task { [weak run, accounts] in
                await begin(signIn: true)
                var failure: Error?
                if signIn.cancelled {
                    failure = CancellationError()
                } else {
                    let worker = Task.detached(priority: .userInitiated) { [weak run] in
                        try accounts.login { [weak run] url, code in
                            Task { @MainActor in
                                guard let run, run.isLive, !signIn.cancelled else { return }
                                run.progress = HostSignInProgress(id: run.progress.id, phase: .waiting, name: "Meta",
                                                                 authorizationURL: url, deviceCode: code)
                            }
                        }
                    }
                    signIn.worker = worker
                    do { try await worker.value } catch { failure = error }
                }
                end()
                // Also after a failure: Muse may have saved a login this host then couldn't confirm.
                didChange()
                guard let run, !signIn.cancelled else { return }
                if let failure {
                    let message = (failure as? RemoteCreateAgentError)?.message ?? "Meta sign-in failed. Try again."
                    run.progress = HostSignInProgress(id: run.progress.id, phase: .failed, name: "Meta", message: message)
                } else {
                    run.progress = HostSignInProgress(id: run.progress.id, phase: .done, name: "Meta")
                }
            }
            return .signIn(run.progress)
        }
        await begin(signIn: false)
        do {
            try await Task.detached(priority: .userInitiated) { [accounts] in
                switch (provider, action) {
                case ("meta", .signOut): try accounts.logout()
                case ("meta-api", .saveKey(let key)): try accounts.setKey(key)
                case ("meta-api", .signOut): try accounts.setKey(nil)
                default: throw RemoteCreateAgentError("Unknown Muse Code account action.")
                }
            }.value
        } catch {
            end()
            throw error
        }
        end()
        didChange()
        return .providers(await inventory())
    }
}
