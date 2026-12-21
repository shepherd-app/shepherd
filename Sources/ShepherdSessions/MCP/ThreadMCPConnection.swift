import Foundation

/// One complete, paginated discovery snapshot on an initialized transport.
struct ThreadMCPCatalog: Sendable {
    let tools: Data // JSON array of tool definitions.
    let hasResources: Bool
    var instructions: String? = nil
}

/// Each transport maintains its session until cancellation or close. The host
/// authorizes the method and target before dispatching a JSON object to request.
protocol ThreadMCPConnection: Sendable {
    func run(publish: @escaping @Sendable (ThreadMCPCatalog) -> Void) async throws
    func request(method: String, params: Data) async throws -> Data
    func close()
}
