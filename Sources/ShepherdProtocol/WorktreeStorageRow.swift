import Foundation

/// A review ticket names one host-inspected target. Clients never supply a filesystem path.
public struct WorktreeStorageRow: Codable, Hashable, Sendable, Identifiable {
    public struct Action: Codable, Hashable, Sendable, Identifiable {
        public let id: UUID
        public let output: String?
        public let bytes: Int64

        public init(id: UUID, output: String?, bytes: Int64) {
            self.id = id
            self.output = output
            self.bytes = bytes
        }
    }

    public var id: String { path }
    public let repository: String
    public let path: String
    public let branch: String
    public let ownership: String
    public let status: String
    public let bytes: Int64?
    public let actions: [Action]

    public init(repository: String, path: String, branch: String, ownership: String,
                status: String, bytes: Int64?, actions: [Action]) {
        self.repository = repository
        self.path = path
        self.branch = branch
        self.ownership = ownership
        self.status = status
        self.bytes = bytes
        self.actions = actions
    }
}
