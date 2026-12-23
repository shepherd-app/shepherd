import Foundation
import ShepherdProtocol
import ShepherdSessions

/// The host's answer to Settings ▸ Antigravity. agy signs in from a terminal, so the only action is to look again.
@MainActor
final class AntigravityAccountStore {
    private let account: AntigravityAccount
    private var last: HostProviderStatus?
    var didChange: () -> Void = {}

    init(account: AntigravityAccount) { self.account = account }

    static func app() -> AntigravityAccountStore { AntigravityAccountStore(account: AntigravityAccount()) }

    func inventory() async -> [HostProviderStatus] { [await read(force: false)] }

    func perform(_ action: HarnessAccountAction, provider: String) async throws -> RemoteHostConfigResult {
        guard provider == AntigravityAccount.provider, action == .check else {
            throw RemoteCreateAgentError("Sign in to Antigravity from its page in Settings on that Mac.")
        }
        return .providers([await read(force: true)])
    }

    /// Says accounts changed when the answer did, or when the person asked to look again.
    private func read(force: Bool) async -> HostProviderStatus {
        let account = account
        let row = await Task.detached(priority: .userInitiated) { account.read(force: force) }.value
        let changed = last.map { $0 != row } ?? false
        last = row
        if force || changed {
            await Task.detached(priority: .userInitiated) { account.forgetModels() }.value
            didChange()
        }
        return row
    }
}
