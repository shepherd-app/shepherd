import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// An agent's changes on iPhone (MobileChanges board): "Changes" over the scope ("Branch · vs
/// main ⌄", the scope menu), the summary with the branch and viewed progress, the file list
/// (each opens its diff), your comments, then Send 1 comment and Commit…, which send the agent
/// its next turn or commit on the host.
struct ChangesScreen: View {
    let ref: AgentRef
    /// Above the fold in iPhone Duo's laptop pose (DuoLaptopChanges): the thread's bar stays, so the head is the column's own
    /// and the options are in the thread's menu.
    var embedded = false
    @Environment(MobileHosts.self) private var hosts
    @Environment(MobileNavigator.self) private var navigator
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var sizeClass
    @FocusState private var editorFocused: Bool

    var body: some View {
        VerticalBars { verticalBars in content(verticalBars: verticalBars) }
    }

    @ViewBuilder private func content(verticalBars: Bool) -> some View {
        // The bars run down the side (iPhone Duo's inner display), so the head starts at the top edge (DuoBookChanges).
        let inline = verticalBars && sizeClass == .regular
        let store = ReviewStores.shared.store(for: ref)
        let presentation = navigator.reviewPresentation.state(for: ref)
        let host = hosts.host(ref.host)
        let agent = host?.agent(ref.agent)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: MobileLayout.reviewCardSpacing) {
                if let problem = store.overview?.turnHistoryProblem {
                    SHBanner(.failed, title: "Turn history", message: problem, stacked: true) {
                        Button("Refresh") { store.refresh() }.buttonStyle(.sh(.ghost, size: .s))
                    }
                }
                ReviewRefreshError(store: store)
                let branch = store.overview?.branch ?? agent?.worktreeBranch
                if !store.entries.isEmpty || branch != nil {
                    ReviewBranchCards(store: store, branch: branch) { presentation.pickingBase = true }
                }
                ReviewLoadState(store: store) { store.refresh() }
                if !store.entries.isEmpty {
                    ReviewSectionHead(title: "Files", note: "Tap a line in a diff to comment on it", shortNote: "Tap a line to comment")
                    SHLazyListCard(store.summaries) { summary in
                        Button { navigator.open(.review(.diff(ref, path: summary.path))) } label: {
                            SHReviewFileRow(SHReviewFileRow.Item(summary)).equatable()
                        }
                        .buttonStyle(.plain)
                    }
                }
                // Also over an empty or failed diff: Send still sends them. One being written on a file the diff leaves out has only
                // this list to be in.
                let unlisted = store.unlistedComments
                let comments = store.comments + unlisted.filter { note in !store.comments.contains { $0.id == note.id } }
                if !comments.isEmpty {
                    ReviewSectionHead(title: "Your comments", count: store.comments.isEmpty ? nil : "\(store.comments.count)")
                    ForEach(comments) { comment in
                        if store.selection == ReviewStore.LineKey(fileID: comment.fileID, lineID: comment.lineID),
                           unlisted.contains(where: { $0.id == comment.id }) {
                            SHCommentEditor(text: store.draftBinding, isFocused: $editorFocused, onSave: { store.saveDraft() },
                                            onCancel: { store.clearSelection() })
                        } else {
                            ReviewCommentCard(comment: comment, showsFile: true,
                                              onEdit: { open(comment, store: store) },
                                              onDelete: { store.deleteComment(fileID: comment.fileID, lineID: comment.lineID) })
                        }
                    }
                }
            }
            .padding(.horizontal, MobileLayout.gutter)
            .padding(.top, SH.Space.xs)
            .padding(.bottom, SH.Space.xl)
        }
        .background(Color.sh.bgWindow)
        .task(id: host?.session) { await BranchStatusStore.of(ref).load(host) }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            ReviewActionBar(store: store, commitDirectly: CommitHooks.available(host: host)
                            ? { navigator.present(.review(.commit(ref))) } : nil) { sent in
                if sent { finishReview() }
            }
        }
        .modifier(DuoColumnHead(shown: verticalBars || embedded, leading: inline || embedded, underBar: embedded) {
            ChangesTitle(store: store, pickBase: { presentation.pickingBase = true }, alignment: inline || embedded ? .leading : .center)
        })
        .modifier(ChangesBar(store: store, presentation: presentation, host: host, verticalBars: verticalBars, embedded: embedded,
                             finishReview: finishReview))
        .sheet(isPresented: Binding(get: { presentation.pickingBase }, set: { presentation.pickingBase = $0 })) {
            ChangesBasePicker(store: store) { presentation.pickingBase = false }
        }
        .task(id: host?.session) { await store.loadIfNeeded(hosts: hosts) }
        .reviewViewer(ref)
        .onChange(of: store.pullRequest) { _, _ in store.refresh() }
        .onChange(of: store.basePreference) { _, _ in store.refresh() }
    }

    private func finishReview() {
        if embedded {
            navigator.finishArrangedReview(ref, hosts: hosts)
        } else if !navigator.finishQueuedReview(ref, hosts: hosts) {
            dismiss()
        }
    }

    /// A comment in the list opens its file's diff with its line selected; with no file here to open, it is edited in the list.
    private func open(_ comment: ReviewComment, store: ReviewStore) {
        store.select(fileID: comment.fileID, lineID: comment.lineID)
        guard store.entry(comment.fileID) != nil else { return }
        navigator.open(.review(.diff(ref, path: comment.filePath)))
    }
}

/// The pushed screen's own bar: its title and ••• menu.
private struct ChangesBar: ViewModifier {
    let store: ReviewStore
    let presentation: ReviewPresentation
    let host: MobileHost?
    let verticalBars: Bool
    let embedded: Bool
    let finishReview: () -> Void

    @ViewBuilder func body(content: Content) -> some View {
        if embedded {
            content
        } else {
            content
                .toolbar(verticalBars ? .automatic : .hidden, for: .tabBar)
                .navigationTitle("Changes")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(removing: verticalBars ? .title : nil)
                .toolbar {
                    if !verticalBars {
                        ToolbarItem(placement: .principal) { Group {
                            ChangesTitle(store: store) { presentation.pickingBase = true }
                        }.shBarTitleType() }
                    }
                    // The system's ••• menu, which overflows with the bar where it runs down the side.
                    ToolbarOverflowMenu {
                        ReviewOptionsItems(store: store,
                                           askAgentToCommit: CommitHooks.available(host: host) ? finishReview : nil)
                    }
                }
        }
    }
}

/// Send 1 comment and Commit… (MobileChanges board), with why a send failed above them. Where
/// the host commits from review, Commit… opens the commit (MobileCommit board) and asking the
/// agent moves to the options menu.
struct ReviewActionBar: View {
    let store: ReviewStore
    /// Opens the commit sheet; nil where the host only takes Commit as a turn.
    var commitDirectly: (() -> Void)? = nil
    /// Called with whether the host took the review.
    let finished: (Bool) -> Void
    @Environment(MobileHosts.self) private var hosts

    var body: some View {
        VStack(spacing: SH.Space.m) {
            if let error = store.actionError {
                SHBanner(.failed, title: "Couldn't send the review", message: error) {
                    Button("Dismiss") { store.actionError = nil }.buttonStyle(.sh(.ghost, size: .s))
                }
                // Its tint is see-through, and it floats over the list.
                .background(Color.sh.bgWindow, in: RoundedRectangle(cornerRadius: SH.Radius.m))
                .padding(.horizontal, MobileLayout.gutter)
            }
            ReviewCopyNotice(store: store)
            ReviewGlassBar {
                ReviewGlassBarItem(title: store.sendTitle) {
                    Task { finished(await store.sendComments(hosts: hosts)) }
                }
                .disabled(!store.canSend)
                .accessibilityHint(store.comments.isEmpty ? "Tap a line in a diff to comment on it" : "Sends your comments as the agent's next message")
                if let commitDirectly {
                    ReviewGlassBarItem(title: "Commit\u{2026}", emphasis: .main, action: commitDirectly)
                        .disabled(!store.canCommit)
                        .accessibilityHint("Choose the files and message, then commit on the host")
                } else {
                    ReviewGlassBarItem(title: "Commit", emphasis: .main) {
                        Task { finished(await store.commit(hosts: hosts)) }
                    }
                    .disabled(!store.canCommit)
                    .accessibilityHint("Asks the agent to commit these changes")
                }
            }
        }
    }
}

/// The review's options, in the bar's ••• menu: refresh, the diff's options and Copy patch,
/// Discard comments, Ask agent to commit where Commit… commits directly (`askAgentToCommit` runs
/// once the agent took it). What to compare is the title's menu.
struct ReviewOptionsItems: View {
    @Bindable var store: ReviewStore
    var askAgentToCommit: (() -> Void)? = nil
    @Environment(MobileHosts.self) private var hosts

    var body: some View {
        Button("Refresh", systemImage: "arrow.clockwise") { store.refresh() }
        ReviewDiffOptionItems(store: store)
        if !store.comments.isEmpty {
            Button("Discard comments", systemImage: "trash", role: .destructive) { store.discardComments() }
        }
        if let askAgentToCommit {
            Button("Ask agent to commit", systemImage: "text.bubble") {
                Task { if await store.commit(hosts: hosts) { askAgentToCommit() } }
            }
            .disabled(!store.canCommit)
        }
    }
}
