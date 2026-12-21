import Foundation
import ShepherdProtocol
import ShepherdSessions

/// Serialize changes to the host's shared Muse login and use the existing, bounded
/// host sign-in registry. Only the initiating client receives the device challenge.
@MainActor
final class MuseAccountStore {
    private let accounts: MuseAccounts
    private(set) var pending = false
    var didChange: () -> Void = {}

    init(accounts: MuseAccounts) { self.accounts = accounts }

    static func app() -> MuseAccountStore {
        let home = ShepherdPaths.supportDirectory().appendingPathComponent("muse", isDirectory: true)
        return MuseAccountStore(accounts: MuseAccounts(home: home))
    }

    func inventory() async -> [HostProviderStatus] {
        await Task.detached(priority: .userInitiated) { [accounts] in accounts.inventory() }.value
    }

    func perform(_ action: HarnessAccountAction, provider: String, runs: RemoteSignIns) async throws -> RemoteHostConfigResult {
        guard !pending else { throw RemoteCreateAgentError("Finish the current Muse Code account change first.") }
        if case ("meta", .signIn) = (provider, action) {
            let run = try runs.begin(key: "muse:meta", name: "Meta")
            pending = true
            let worker = Task.detached(priority: .userInitiated) { [accounts, weak run] in
                try accounts.login { [weak run] url, code in
                    Task { @MainActor in
                        guard let run, run.isLive else { return }
                        run.progress = HostSignInProgress(id: run.progress.id, phase: .waiting, name: "Meta",
                                                         authorizationURL: url, deviceCode: code)
                    }
                }
            }
            run.cancel = { worker.cancel() }
            Task { [weak run] in
                defer { pending = false }
                do {
                    try await worker.value
                    if let run { run.progress = HostSignInProgress(id: run.progress.id, phase: .done, name: "Meta") }
                    didChange()
                } catch {
                    guard let run else { return }
                    let message = (error as? RemoteCreateAgentError)?.message ?? "Meta sign-in failed. Try again."
                    run.progress = HostSignInProgress(id: run.progress.id, phase: .failed, name: "Meta", message: message)
                }
            }
            return .signIn(run.progress)
        }
        pending = true
        defer { pending = false }
        try await Task.detached(priority: .userInitiated) { [accounts] in
            switch (provider, action) {
            case ("meta", .signOut): try accounts.logout()
            case ("meta-api", .saveKey(let key)): try accounts.setKey(key)
            case ("meta-api", .signOut): try accounts.setKey(nil)
            default: throw RemoteCreateAgentError("Unknown Muse Code account action.")
            }
        }.value
        didChange()
        return .providers(await inventory())
    }
}
