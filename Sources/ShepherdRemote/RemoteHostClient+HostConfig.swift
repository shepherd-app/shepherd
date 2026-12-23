import Foundation
import ShepherdProtocol

extension RemoteHostClient {
    /// Changes the host's MCP servers, subagent profiles, sign-ins or extensions (Settings on a client). A
    /// host without `hostConfigCapability` takes none: this throws `update_required` before
    /// sending anything, so a secret never reaches a host that can't use it.
    public func hostConfig(_ request: RemoteHostConfigRequest) async throws -> RemoteHostConfigResult {
        guard supports(.hostConfig) else {
            throw RemoteHostClientError.rejected(
                code: "update_required", message: "Update Shepherd on the host to change its MCP servers, subagents and sign-ins from here."
            )
        }
        switch request {
        case .harnessAccount:
            guard supports(.harnessAccounts) else {
                throw RemoteHostClientError.rejected(code: "update_required", message: "Update Shepherd to manage harness accounts.")
            }
        case .worktreeStorage:
            guard supports(.worktreeStorage) else {
                throw RemoteHostClientError.rejected(code: "update_required", message: "Update Shepherd on the host to review worktree storage.")
            }
        case .extensionSetEnabled, .extensionRemove, .extensionAddGit:
            // An older host can't decode these and would answer with a decoding error.
            guard supports(.hostExtensions) else {
                throw RemoteHostClientError.rejected(code: "update_required", message: "Update Shepherd on the host to change its extensions from here.")
            }
        default: break
        }
        let make: (Int) -> RemoteRequest = { .hostConfig(id: $0, request: request) }
        // Saving or refreshing a server connects it on the host, and every other MCP change waits for a listing already
        // under way. A key is checked with the provider, sign-ins and extensions are read back by helpers, and adding
        // from Git clones the repository.
        let reply = switch request {
        case .worktreeStorage, .mcpSave, .mcpImport, .mcpRefresh, .mcpSetEnabled, .mcpSetExposure, .mcpSetTools, .mcpRemove,
             .mcpSignOut, .providerKey, .providerSignIn, .providerSignOut, .providerAccount, .harnessAccount,
             .extensionSetEnabled, .extensionRemove, .extensionAddGit:
            try await slowRequest(timeout: 120, make)
        default: try await self.request(make)
        }
        switch reply {
        case .hostConfig(_, let result): return result
        case .error(_, let code, let message): throw RemoteHostClientError.rejected(code: code, message: message)
        default: throw RemoteHostClientError.rejected(code: "protocol", message: "unexpected configuration reply")
        }
    }
}
