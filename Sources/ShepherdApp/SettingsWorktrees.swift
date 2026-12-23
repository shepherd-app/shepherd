import ShepherdRemote
import ShepherdSessions
import SwiftUI
import ShepherdUI
import ShepherdViews

// MARK: Worktrees

/// Settings ▸ Git: how worktree agents are created, commit and are deleted. Every automated
/// behavior in the worktree flows is opt-out here. Only closing a merged pull request's thread
/// deletes a branch on GitHub.
struct WorktreeSettings: View {
    @Bindable var settings: AppSettings

    let client: (any SettingsClient)?
    @State private var showingStorage = false

    init(settings: AppSettings? = nil, client: (any SettingsClient)? = nil) {
        self.client = client
        self.settings = settings ?? .shared
    }

    var body: some View {
        if showingStorage {
            Button("‹ Git") { showingStorage = false }
            SettingsPage(title: SettingsCatalog.Row.worktreeStorage.title) {
                WorktreeStorageList(client: client, spacing: AppLayout.settingsGroupSpacing) { repository, rows in
                    SettingsGroup(title: repository) { rows }
                }
            }
        } else {
            gitSettings
        }
    }

    private var gitSettings: some View {
        SettingsPage(title: SettingsCatalog.Page.git.title) {
            ForEach(SettingsCatalog.groups(on: .git)) { group in
                SettingsCatalogGroup(group) { row in
                    switch row {
                    case .worktreeStorage: SettingsRow(row) { Button("Review…") { showingStorage = true } }
                    case .branchFrom:
                        SettingsRow(row) {
                            SHSegmentedPicker(row.label, selection: $settings.worktreeBaseMode, options: Self.branchChoices)
                        }
                    case .fetchFirst: SettingsRow(row) { SettingsSwitch(row, isOn: $settings.worktreeFetchBeforeCreate) }
                    case .draftCommits: SettingsRow(row) { SettingsSwitch(row, isOn: $settings.worktreeGeneratePRDescription) }
                    case .closeOnMerge: SettingsRow(row) { SettingsSwitch(row, isOn: $settings.worktreeCloseOnMerge) }
                    case .worktreeDelete:
                        SettingsRow(row) {
                            SHSegmentedPicker(row.label, selection: $settings.worktreeDeleteAction, options: Self.deleteChoices)
                        }
                    default: SettingsUndrawnRow(row: row)
                    }
                }
            }
        }
    }

    // This Mac's own types for the two choices, by the values both save.
    private static let branchChoices = SettingsCatalog.branchChoices.compactMap { choice in
        WorktreeBaseMode(rawValue: choice.0.rawValue).map { ($0, choice.1) }
    }
    private static let deleteChoices = SettingsCatalog.worktreeDeleteChoices.compactMap { choice in
        WorktreeDeleteAction(rawValue: choice.0.rawValue).map { ($0, choice.1) }
    }
}
