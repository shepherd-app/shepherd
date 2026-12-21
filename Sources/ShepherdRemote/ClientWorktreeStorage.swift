import Foundation
import Observation
import ShepherdProtocol

@MainActor @Observable
public final class ClientWorktreeStorage {
    public struct Review: Identifiable {
        public let action: WorktreeStorageRow.Action
        public let path: String
        public var id: UUID { action.id }
        public var title: String { action.output == nil ? "Remove this checkout?" : "Move build output to Trash?" }
        public var message: String {
            if let output = action.output {
                return "\(path)/\(output)\n\nThe checkout stays. Empty Trash separately to reclaim space."
            }
            return "\(path)\n\nThe local branch stays in Git."
        }
    }

    public private(set) var rows: [WorktreeStorageRow] = []
    public private(set) var busy = false
    public private(set) var problem: String?
    public var review: Review?
    public init() {}

    public struct Group: Identifiable {
        public let id: String
        public let rows: [WorktreeStorageRow]
    }

    public var groups: [Group] {
        Dictionary(grouping: rows, by: \.repository).map { Group(id: $0.key, rows: $0.value) }
            .sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
    }

    public var summary: String {
        if busy { return "Checking worktrees…" }
        if let problem { return problem }
        if rows.isEmpty { return "No linked worktrees found in this host’s spaces." }
        let total = rows.compactMap(\.bytes).reduce(0, +)
        return "\(rows.count) linked · \(Self.size(total)) estimated" + (rows.contains { $0.bytes == nil } ? " (partial)" : "")
    }

    public static func size(_ bytes: Int64?) -> String {
        guard let bytes else { return "Size unknown" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    public func select(_ action: WorktreeStorageRow.Action, in row: WorktreeStorageRow) {
        review = Review(action: action, path: row.path)
    }

    public func load(_ client: (any SettingsClient)?, confirmation: UUID? = nil) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        rows = []
        problem = nil
        guard let client else { problem = "Reconnect to the host, then rescan."; return }
        do {
            guard case .worktreeStorage(let result) = try await client.hostConfig(.worktreeStorage(confirmation: confirmation)) else {
                problem = "Update the host, then rescan."
                return
            }
            rows = result
        } catch {
            problem = confirmation == nil ? "Couldn’t inspect worktrees. Check the host and rescan." : "Cleanup couldn’t be confirmed. Rescan to check what changed."
        }
    }
}
