import SwiftUI
import ShepherdUI
import ShepherdProtocol
import ShepherdRemote

/// Settings ▸ Git ▸ Worktree storage: a host's linked worktrees by repository, what each takes on disk, and what can be
/// cleaned up, each removal confirmed. `group` is the app's own titled card.
public struct WorktreeStorageList<Card: View>: View {
    public typealias Rows = ForEach<[WorktreeStorageRow], WorktreeStorageRow.ID, WorktreeStorageRowView>

    let client: (any SettingsClient)?
    let spacing: CGFloat
    let group: (String, Rows) -> Card
    @State private var storage = ClientWorktreeStorage()

    public init(client: (any SettingsClient)?, spacing: CGFloat, @ViewBuilder group: @escaping (String, Rows) -> Card) {
        self.client = client
        self.spacing = spacing
        self.group = group
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            HStack {
                Text(storage.summary).font(.sh(.caption)).foregroundStyle(Color.sh.textSecondary)
                Spacer()
                Button("Rescan") { Task { await storage.load(client) } }.disabled(storage.busy)
            }
            ForEach(storage.groups) { repository in
                group(repository.id, ForEach(repository.rows) { row in
                    WorktreeStorageRowView(row: row) { storage.select($0, in: row) }
                })
            }
            Text("Shared disk blocks can make actual savings smaller. Branches stay in Git.")
                .font(.sh(.caption)).foregroundStyle(Color.sh.textSecondary)
        }
        .task { await storage.load(client) }
        .alert(item: $storage.review) { review in
            Alert(title: Text(review.title), message: Text(review.message),
                  primaryButton: .destructive(Text(review.action.output == nil ? "Remove checkout" : "Move to Trash")) {
                      Task { await storage.load(client, confirmation: review.id) }
                  }, secondaryButton: .cancel())
        }
    }
}

/// One worktree: its branch and size, who owns it, its state and folder, and a button for each thing that can go.
public struct WorktreeStorageRowView: View {
    let row: WorktreeStorageRow
    let review: (WorktreeStorageRow.Action) -> Void

    public var body: some View {
        VStack(alignment: .leading, spacing: SH.Space.xs) {
            HStack {
                Text(row.branch).font(.sh(.headline))
                Spacer()
                Text(ClientWorktreeStorage.size(row.bytes))
            }
            Text(row.ownership)
            Text(row.status)
            Text(row.path).font(.sh(.caption)).textSelection(.enabled)
            ForEach(row.actions) { action in
                Button(action.output.map { "Review \($0) (\(ClientWorktreeStorage.size(action.bytes)))…" } ?? "Review removal…") { review(action) }
            }
        }
        .font(.sh(.ui))
        .padding(SH.Space.l)
    }
}
