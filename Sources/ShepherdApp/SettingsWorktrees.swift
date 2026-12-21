import ShepherdRemote
import ShepherdSessions
import SwiftUI
import ShepherdUI

// MARK: Worktrees

/// Settings ▸ Git: how worktree agents are created, commit and are deleted. Every automated
/// behavior in the worktree flows is opt-out here. Only closing a merged pull request's thread
/// deletes a branch on GitHub.
struct WorktreeSettings: View {
    @Bindable var settings: AppSettings

    let client: (any SettingsClient)?
    @State private var showingStorage = false
    @State private var storage = ClientWorktreeStorage()

    init(settings: AppSettings? = nil, client: (any SettingsClient)? = nil) {
        self.client = client
        self.settings = settings ?? .shared
    }

    var body: some View {
        if showingStorage {
            Button("‹ Git") { showingStorage = false }
            SettingsPage(title: "Worktree storage") {
                HStack {
                    Text(storage.summary).font(.sh(.caption)).foregroundStyle(Color.sh.textSecondary)
                    Spacer()
                    Button("Rescan") { Task { await storage.load(client) } }.disabled(storage.busy)
                }
                ForEach(storage.groups) { group in
                    SettingsGroup(title: group.id) {
                        ForEach(group.rows) { row in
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
                                    Button(action.output.map { "Review \($0) (\(ClientWorktreeStorage.size(action.bytes)))…" } ?? "Review removal…") {
                                        storage.select(action, in: row)
                                    }
                                }
                            }
                            .font(.sh(.ui))
                            .padding(SH.Space.l)
                        }
                    }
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
        } else {
            gitSettings
        }
    }

    private var gitSettings: some View {
        SettingsPage(title: "Git") {
            SettingsGroup(title: "Storage") {
                SettingsRow(title: "Worktree storage", subtitle: "Inspect disk usage and review cleanup") {
                    Button("Review…") { showingStorage = true }
                }
            }
            SettingsGroup(title: "New worktrees") {
                SettingsRow(title: "Branch from") {
                    SHSegmentedPicker("Base branch", selection: $settings.worktreeBaseMode,
                                      options: [(WorktreeBaseMode.fresh, "Remote default"), (.head, "Current branch")])
                }
                SettingsRow(title: "Fetch first", subtitle: "So remote default is the latest") {
                    SettingsSwitch(label: "Fetch before creating", isOn: $settings.worktreeFetchBeforeCreate)
                }
            }
            SettingsGroup(title: "When work is done") {
                SettingsRow(title: "Draft commit messages", subtitle: "Off writes them from the file list") {
                    SettingsSwitch(label: "Draft commit messages", isOn: $settings.worktreeGeneratePRDescription)
                }
                SettingsRow(title: "Close the thread when its PR merges", subtitle: "Deletes its worktree and branch") {
                    SettingsSwitch(label: "Close threads when their pull request merges", isOn: $settings.worktreeCloseOnMerge)
                }
            }
            SettingsGroup(title: "Deleting a worktree agent") {
                SettingsRow(title: "Worktree", subtitle: "Ask still asks when work isn’t saved") {
                    SHSegmentedPicker("Deleting a worktree agent", selection: $settings.worktreeDeleteAction,
                                      options: [(WorktreeDeleteAction.ask, "Ask"), (.keepWorktree, "Keep"), (.removeWorktree, "Remove")])
                }
            }
        }
    }
}
