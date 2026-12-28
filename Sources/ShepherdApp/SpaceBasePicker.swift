import SwiftUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSessions
import ShepherdUI

/// A space's base branch in Settings ▸ Spaces (BaseSyncMacSettings): the same `Space.worktreeBase` the new-worktree picker's
/// "Default for this project" pins.
@MainActor
struct SpaceBaseSetting {
    /// The branch chosen; nil follows origin's default.
    let value: String?
    let load: () async throws -> ChangesBranches
    /// What following origin's default means now ("main").
    let originDefault: () async -> String?
    let choose: (String?) -> Void

    init(value: String?, load: @escaping () async throws -> ChangesBranches, originDefault: @escaping () async -> String?,
         choose: @escaping (String?) -> Void) {
        self.value = value
        self.load = load
        self.originDefault = originDefault
        self.choose = choose
    }

    /// Nil for a space this Mac's workspace doesn't hold.
    init?(vm: ShepherdViewModel, space id: SpaceID) {
        guard let space = vm.state.spaces.first(where: { $0.id == id }) else { return nil }
        let path = space.path
        self.init(value: space.worktreeBase, load: { try await vm.hostBranches(space: id) },
                  originDefault: { await Task.detached { BranchCardGitReader.read(cwd: path, base: nil).base }.value },
                  choose: { vm.setWorktreeBase($0, for: id) })
    }
}

struct SpaceBaseRow: View {
    let setting: SpaceBaseSetting
    @State private var choosing = false

    var body: some View {
        SettingsRow(title: "Base branch", subtitle: "Changes, Update and new worktrees in this space use it", wrapsSubtitle: true) {
            Button { choosing = true } label: { SHPopupLabel(setting.value ?? "Origin’s default", mono: setting.value != nil) }
                .buttonStyle(.plain)
                .accessibilityLabel("Base branch")
                .accessibilityValue(setting.value ?? "Origin’s default")
                .popover(isPresented: $choosing, arrowEdge: .bottom) {
                    SpaceBasePicker(setting: setting) { choosing = false }
                }
        }
    }
}

/// Search, "Follow origin's default", then the space's branches, newest first after the one in use.
struct SpaceBasePicker: View {
    let setting: SpaceBaseSetting
    let close: () -> Void
    @State private var branches: ChangesBranches?
    @State private var originDefault: String?
    @State private var failure: String?
    @State private var query = ""
    @FocusState private var searching: Bool

    var body: some View {
        let options = branches.map { changesBaseOptions($0, selected: setting.value ?? "", query: query, includeCurrent: true) } ?? []
        SHPopMenu(width: AppLayout.branchPickerWidth) {
            SHPopMenuSearch(text: $query, prompt: "Search branches", isFocused: $searching,
                            onSubmit: { if let first = options.first { pick(first.name) } }, onEscape: close)
            if query.isEmpty {
                SHPopMenuRow("Follow origin’s default", lead: .check(setting.value == nil), trailing: originDefault) { pick(nil) }
                SHPopMenuSeparator()
            }
            if branches != nil {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(options) { option in
                            SHPopMenuRow(option.name, mono: true, lead: .check(option.selected), trailing: option.age) { pick(option.name) }
                        }
                    }
                }
                .frame(maxHeight: AppLayout.branchPickerListMaxHeight)
                .fixedSize(horizontal: false, vertical: true)
                if options.isEmpty { SHPopMenuNote(query.isEmpty ? "No branches here." : "No branch matches “\(query)”.") }
            } else {
                SHPopMenuNote(failure ?? "Reading branches…")
            }
        }
        .task {
            searching = true
            do { branches = try await setting.load() }
            catch RemoteHostClientError.rejected(_, let message) { failure = message } // the host's own refusal
            catch { failure = (error as? ChangesError)?.message ?? "Couldn’t read this space’s branches." }
        }
        .task { originDefault = await setting.originDefault() }
    }

    private func pick(_ base: String?) {
        setting.choose(base)
        close()
    }
}
