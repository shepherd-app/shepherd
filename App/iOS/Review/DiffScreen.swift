import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// One file's diff on iPhone (MobileDiff board): wrapped, syntax-colored lines with changed
/// words tinted and long runs folded (tap to show them), comments under their lines, and Next
/// file. The host sends a file's hunks when it is opened. Tapping a line selects
/// it; the bar at the bottom writes its comment. Mark viewed in the toolbar.
struct DiffScreen: View {
    let ref: AgentRef
    let path: String
    /// Above the fold in iPhone Duo's laptop pose (DuoLaptopChangesDiff): its title and buttons take the thread's bar.
    var embedded = false
    @Environment(MobileHosts.self) private var hosts
    @Environment(MobileNavigator.self) private var navigator
    @FocusState private var commentFocused: Bool
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        VerticalBars { verticalBars in content(verticalBars: verticalBars) }
    }

    @ViewBuilder private func content(verticalBars: Bool) -> some View {
        let store = ReviewStores.shared.store(for: ref)
        // Not from the scope being left behind, which can hold a file whose path only ends the same.
        let waits = store.awaitsScope && store.loaded
        // Next file moves through the review without stacking screens.
        let presentation = navigator.reviewPresentation.state(for: ref)
        let stepped = presentation.step.flatMap { $0.path == path ? $0.fileID : nil }
        let entry = waits ? nil : store.entry(stepped) ?? store.entry(matching: path)
        let summary = store.summaries.first { $0.id == entry?.id }
        let position = entry.flatMap { store.index(of: $0.id) }
        // Where the bars run down the side (iPhone Duo) the file's name heads the diff's own column.
        let leading = verticalBars && sizeClass == .regular
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ReviewRefreshError(store: store).padding(store.loadError == nil ? 0 : SH.Space.l)
                if let entry {
                    let state = store.state(of: entry.id)
                    if state == .lines {
                        ReviewDiffRows(store: store, fileID: entry.id, gutters: 1, inlineEditor: false, tintedHunks: true,
                                       editorFocused: $commentFocused)
                        if store.truncated.contains(entry.id) { ReviewTruncatedNote() }
                    } else {
                        ReviewFileNotice(state: state) { store.ensure(entry.id) }
                    }
                } else if waits {
                    ReviewFileNotice(state: store.scopeIdle ? .idle : .loading) { store.refresh() }
                } else {
                    ReviewLoadState(store: store) { store.refresh() }
                    if store.loaded, !store.entries.isEmpty {
                        SHEmptyState(Text("Not in this diff"), message: "\(path) has no changes here.")
                    }
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Color.sh.bgWindow)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let label = store.selectionLabel, let selection = store.selection, selection.fileID == entry?.id {
                SHLineCommentBar(lineLabel: label, text: store.draftBinding, isFocused: $commentFocused,
                                 canDelete: store.comment(fileID: selection.fileID, lineID: selection.lineID) != nil,
                                 onSend: { store.saveDraft(); commentFocused = false },
                                 onDelete: { store.deleteComment(fileID: selection.fileID, lineID: selection.lineID) },
                                 onDone: { store.clearSelection(); commentFocused = false })
                    .padding(.horizontal, MobileLayout.gutter)
                    .padding(.top, MobileLayout.touchBarFade)
                    .padding(.bottom, SH.Space.xs)
                    .background(LinearGradient(colors: [Color.sh.bgWindow.opacity(0), Color.sh.bgWindow], startPoint: .top, endPoint: .center))
            }
        }
        .modifier(DuoColumnHead(shown: verticalBars, leading: leading) {
            DiffTitle(summary: summary, position: position, count: store.entries.count, alignment: leading ? .leading : .center)
        })
        .toolbar(verticalBars || embedded ? .automatic : .hidden, for: .tabBar)
        .navigationTitle(summary?.name ?? reviewPathParts(path).name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(removing: verticalBars ? .title : nil)
        .toolbar {
            if !verticalBars {
                ToolbarItem(placement: .principal) { Group {
                    DiffTitle(summary: summary, position: position, count: store.entries.count)
                }.shBarTitleType() }
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                if let entry {
                    let viewed = store.viewed.contains(entry.id)
                    Button(viewed ? "Mark unviewed" : "Mark viewed", systemImage: viewed ? "checkmark.circle.fill" : "checkmark.circle") {
                        store.toggleViewed(entry.id)
                    }
                    .tint(viewed ? Color.sh.done : Color.sh.textPrimary)
                    if let next = store.entry(after: entry.id) {
                        Button("Next file", systemImage: "chevron.down") {
                            store.leaveFile()
                            presentation.step = .init(path: path, fileID: next.id)
                        }
                        .tint(Color.sh.textPrimary)
                        .accessibilityHint("Shows \(reviewPathParts(next.path).name)")
                    }
                    if ReviewRevertStore.available(store, host: hosts.host(ref.host)) {
                        ReviewRevertButton(store: store, file: entry)
                    }
                }
            }
        }
        .task(id: hosts.host(ref.host)?.session) { await store.loadIfNeeded(hosts: hosts) }
        .reviewViewer(ref)
        // The file's hunks come when it is read, and the next file's are fetched meanwhile.
        .task(id: entry?.id) {
            guard let entry else { return }
            store.ensure(entry.id)
            if let next = store.entry(after: entry.id) { store.ensure(next.id) }
        }
        .onChange(of: store.entries.count) { _, _ in
            if let entry { store.ensure(entry.id) }
        }
        .onDisappear { store.leaveFile() }
    }
}

/// "FleetView.swift" over "App/iOS · 2 of 3 · +9 −7".
private struct DiffTitle: View {
    let summary: ReviewFileSummary?
    let position: Int?
    let count: Int
    var alignment: HorizontalAlignment = .center

    var body: some View {
        VStack(alignment: alignment, spacing: SH.Space.xxs) {
            Text(summary?.name ?? "Diff")
                .font(.shBarMono(MobileLayout.touchBodyFont - 1, .semibold))
                .foregroundStyle(Color.sh.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
            if let summary {
                Text(subtitle(summary))
                    .font(.shBar(.caption))
                    .foregroundStyle(Color.sh.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func subtitle(_ summary: ReviewFileSummary) -> String {
        let directory = summary.directory.hasSuffix("/") ? String(summary.directory.dropLast()) : summary.directory
        let place = position.map { "\($0 + 1) of \(count)" }
        return [directory.isEmpty ? nil : directory, place, "+\(summary.added) \u{2212}\(summary.removed)"].compactMap { $0 }.joined(separator: " \u{00B7} ")
    }
}
