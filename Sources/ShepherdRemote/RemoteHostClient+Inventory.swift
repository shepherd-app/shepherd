import Foundation
import ShepherdProtocol

extension RemoteHostClient {
    /// Reads the host's MCP servers, subagent profiles, providers or extensions (Settings on the iPhone and
    /// the iPad), read-only. A host without `hostInventoryCapability` has none to share: this
    /// throws `update_required` before sending anything.
    public func hostInventory(_ request: RemoteHostInventoryRequest) async throws -> RemoteHostInventoryResult {
        if case .harnessAccounts = request, !supports(.harnessAccounts) {
            throw RemoteHostClientError.rejected(code: "update_required", message: "Update Shepherd to read harness accounts.")
        }
        guard supports(.hostInventory) else {
            throw RemoteHostClientError.rejected(
                code: "update_required", message: "Update Shepherd on the host to see its MCP servers, subagents and sign-ins from here."
            )
        }
        if request == .extensions, !supports(.hostExtensions) {
            throw RemoteHostClientError.rejected(code: "update_required", message: "Update Shepherd on the host to see its extensions from here.")
        }
        // Listing MCP servers connects every one of them on the host; sign-ins and extensions are read by helpers there.
        let make: (Int) -> RemoteRequest = { .hostInventory(id: $0, request: request) }
        let reply = switch request {
        case .mcp, .providers, .extensions, .harnessAccounts: try await slowRequest(timeout: 120, make)
        default: try await self.request(make)
        }
        switch reply {
        case .hostInventory(_, let result): return result
        case .error(_, let code, let message): throw RemoteHostClientError.rejected(code: code, message: message)
        default: throw RemoteHostClientError.rejected(code: "protocol", message: "unexpected inventory reply")
        }
    }
}
