import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// The close of a sheet drawn over one column (`ForgeSheetPresenter`): the system's `dismiss` does nothing there.
private struct ColumnSheetCloseKey: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}

extension EnvironmentValues {
    var columnSheetClose: (() -> Void)? {
        get { self[ColumnSheetCloseKey.self] }
        set { self[ColumnSheetCloseKey.self] = newValue }
    }
}

/// Presents a sheet over an item. Where the page is one half of a folded iPhone Duo (`inColumn`, DuoBookPRMerge) the system puts a
/// sheet over the left half whatever shows it, so the sheet is drawn over this page's own column instead: a card on a scrim, 8pt in
/// from the column's edges. Everywhere else it is the system's sheet.
struct ForgeSheetPresenter<Sheet: View>: ViewModifier {
    @Binding var item: ForgeSheet?
    let inColumn: Bool
    let onDismiss: () -> Void
    @ViewBuilder let sheet: (ForgeSheet) -> Sheet

    // One structure whichever way it presents, so the page keeps its identity as the hinge is read.
    func body(content: Content) -> some View {
        content
            .overlay { if inColumn { column } }
            .shAnimation(.sheet, value: item?.id)
            .sheet(item: Binding(get: { inColumn ? nil : item }, set: { item = $0 }), onDismiss: onDismiss, content: sheet)
    }

    @ViewBuilder private var column: some View {
        if let current = item {
            ZStack {
                Color.sh.scrim
                    .ignoresSafeArea()
                    .onTapGesture(perform: close)
                    .accessibilityHidden(true)
                sheet(current)
                    .environment(\.columnSheetClose, close)
                    .frame(maxHeight: .infinity)
                    .shCard(radius: MobileLayout.sidePaneRadius, fill: Color.sh.bgWindow, line: Color.sh.lineSubtle, lift: true)
                    .padding(MobileLayout.sidePaneInset)
                    .shTransition(.sheet, edge: .bottom)
            }
            .transition(.opacity)
            .accessibilityAddTraits(.isModal)
        }
    }

    private func close() {
        item = nil
        onDismiss()
    }
}

/// Review #31 (MobilePRReview): the review's text, Comment, Approve or Request changes, and Also
/// send to the agent, which hands the reviewers' comments and this one to the pull request's
/// thread (`ForgeBriefs.feedbackPrompt`).
struct ForgeReviewSheet: View {
    let key: ForgeItemKey
    let model: ForgePullRequestModel
    @Environment(MobileHosts.self) private var hosts
    @Environment(MobileNavigator.self) private var navigator
    @Environment(ThreadStores.self) private var threads
    @Environment(\.dismiss) private var systemDismiss
    @Environment(\.columnSheetClose) private var columnClose
    private func dismiss() { if let columnClose { columnClose() } else { systemDismiss() } }
    @State private var sending = false
    @State private var problem: String?
    @FocusState private var focused: Bool

    init(key: ForgeItemKey, model: ForgePullRequestModel) {
        self.key = key
        self.model = model
    }

    private var store: ForgeStore { ForgeStore.of(hosts) }
    private var draft: ForgeReviewDraft { store.reviewDrafts[key] ?? ForgeReviewDraft() }
    private var sendToAgent: Bool { draft.sendToAgent ?? (model.thread != nil) }

    private func edit(_ change: (inout ForgeReviewDraft) -> Void) {
        var next = draft
        change(&next)
        store.reviewDrafts[key] = next
    }

    var body: some View {
        let body = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let verdict = draft.verdict
        // GitHub takes an approval without words, never a comment or a change request.
        let ready = !sending && !store.busy.contains(key) && (verdict == .approve || !body.isEmpty)
        ForgeSheetFrame(title: "Review #\(key.ref.number)", action: "Submit review", ready: ready, problem: problem, submit: submit) {
            ForgeTextBox(text: Binding(get: { draft.text }, set: { text in edit { $0.text = text } }),
                         prompt: "Leave a comment", focused: $focused)
            SHListCard {
                ForEach(ForgeReviewVerdict.allCases, id: \.self) { option in
                    ForgeChoiceRow(title: ForgePresentation.title(option), subtitle: option == .comment ? "Feedback without a verdict" : nil,
                                   selected: verdict == option) { edit { $0.verdict = option } }
                }
            }
            SHListCard {
                ForgeSwitchRow(title: "Also send to the agent",
                               subtitle: model.thread.map { "The thread fixes it on \($0.branch ?? model.detail.summary.headRef)" }
                                   ?? "Starts a thread on \(model.detail.summary.headRef)",
                               isOn: Binding(get: { sendToAgent }, set: { on in edit { $0.sendToAgent = on } }))
            }
        }
        .onCancel { store.reviewDrafts[key] = nil }
    }

    private func submit() {
        let body = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let verdict = draft.verdict, toAgent = sendToAgent, forge = store
        sending = true
        problem = nil
        Task {
            defer { sending = false }
            guard await forge.change(.review(ref: key.ref, verdict: verdict, body: body), for: key) else {
                problem = forge.failure
                forge.failure = nil
                return
            }
            forge.reviewDrafts[key] = nil
            if toAgent {
                var comments = model.lineComments
                if !body.isEmpty {
                    comments.append(ForgeLineComment(id: 0, author: model.detail.viewer ?? "me", path: "the pull request", line: nil,
                                                     diffHunk: "", body: body, createdAt: Date()))
                }
                let brief = ForgeBriefs.feedbackPrompt(model.detail, comments: comments, repoPath: forge.repoPath(key))
                dismiss()
                if let problem = await ForgeAgent.run(brief, host: key.host, hosts: hosts, threads: threads, navigator: navigator) {
                    forge.failure = problem
                }
            } else {
                dismiss()
            }
        }
    }
}

/// Merge #31 (MobilePRMerge, DuoBookPRMerge): why it's blocked, the method, Merge when ready,
/// Delete the branch and Remove the worktree (the confirmed Delete Worktree, once merged).
struct ForgeMergeSheet: View {
    let key: ForgeItemKey
    let model: ForgePullRequestModel
    /// The thread whose worktree to remove once the sheet has gone.
    let removeWorktree: (AgentRef) -> Void
    @Environment(MobileHosts.self) private var hosts
    @Environment(MobileNavigator.self) private var navigator
    @Environment(\.dismiss) private var systemDismiss
    @Environment(\.columnSheetClose) private var columnClose
    private func dismiss() { if let columnClose { columnClose() } else { systemDismiss() } }
    @State private var sending = false
    @State private var problem: String?

    init(key: ForgeItemKey, model: ForgePullRequestModel, removeWorktree: @escaping (AgentRef) -> Void) {
        self.key = key
        self.model = model
        self.removeWorktree = removeWorktree
    }

    private var store: ForgeStore { ForgeStore.of(hosts) }
    private var draft: ForgeMergeDraft { navigator.forgeWindow.mergeDraft }
    private var method: ForgeMergeMethod {
        let detail = model.detail
        return draft.method.flatMap { detail.mergeMethods.contains($0) ? $0 : nil }
            ?? detail.defaultMergeMethod.flatMap { detail.mergeMethods.contains($0) ? $0 : nil }
            ?? detail.mergeMethods.first ?? .squash
    }
    private var whenReady: Bool { draft.whenReady ?? (model.blocked != nil || model.detail.autoMerge) }
    private var deleteBranch: Bool { draft.deleteBranch ?? true }
    private var removesWorktree: Bool { draft.removesWorktree ?? (model.thread?.worktreePath != nil) }

    private func edit(_ change: (inout ForgeMergeDraft) -> Void) {
        change(&navigator.forgeWindow.mergeDraft)
    }

    var body: some View {
        let detail = model.detail
        ForgeSheetFrame(title: "Merge #\(key.ref.number)", action: whenReady ? "Merge when ready" : ForgePresentation.title(method),
                        ready: !sending && !store.busy.contains(key) && (model.blocked == nil || whenReady), problem: problem,
                        submit: submit) {
            if let blocked = model.blocked {
                ReviewNoticeCard(title: ForgePresentation.blockedTitle.trimmingCharacters(in: CharacterSet(charactersIn: ".")), message: blocked)
            }
            SHListCard {
                ForEach(detail.mergeMethods, id: \.self) { option in
                    ForgeChoiceRow(title: ForgePresentation.title(option),
                                   subtitle: option == .squash ? "One commit on \(detail.summary.baseRef)" : nil,
                                   selected: method == option) { edit { $0.method = option } }
                }
            }
            SHListCard {
                ForgeSwitchRow(title: "Merge when ready", subtitle: "After review and checks pass",
                               isOn: Binding(get: { whenReady }, set: { on in edit { $0.whenReady = on } }))
                if !detail.deletesBranchOnMerge {
                    ForgeSwitchRow(title: "Delete the branch", subtitle: nil,
                                   isOn: Binding(get: { deleteBranch }, set: { on in edit { $0.deleteBranch = on } }))
                }
                if model.thread?.worktreePath != nil {
                    ForgeSwitchRow(title: "Remove the worktree", subtitle: model.hostName,
                                   isOn: Binding(get: { removesWorktree }, set: { on in edit { $0.removesWorktree = on } }))
                }
            }
        }
    }

    private func submit() {
        // What the person saw as they sent: closing the sheet meanwhile clears the draft.
        let method = method, whenReady = whenReady, removesWorktree = removesWorktree
        let deleteBranch = deleteBranch && !model.detail.deletesBranchOnMerge
        let thread = model.thread?.agentID, forge = store
        sending = true
        problem = nil
        Task {
            defer { sending = false }
            let request = RemoteForgeRequest.merge(ref: key.ref, method: method, whenReady: whenReady, deleteBranch: deleteBranch)
            guard await forge.change(request, for: key) else {
                problem = forge.failure
                forge.failure = nil
                return
            }
            // A merge that waits leaves the worktree; it goes once the merge happened (Clean up).
            if removesWorktree, !whenReady, let thread { removeWorktree(AgentRef(host: key.host, agent: thread)) }
            dismiss()
        }
    }
}

/// Comment on an issue or pull request.
struct ForgeCommentSheet: View {
    let key: ForgeItemKey
    @Environment(MobileHosts.self) private var hosts
    @Environment(\.dismiss) private var systemDismiss
    @Environment(\.columnSheetClose) private var columnClose
    private func dismiss() { if let columnClose { columnClose() } else { systemDismiss() } }
    @State private var sending = false
    @State private var problem: String?
    @FocusState private var focused: Bool

    var body: some View {
        let store = ForgeStore.of(hosts)
        let body = (store.commentDrafts[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        ForgeSheetFrame(title: "Comment on #\(key.ref.number)", action: "Comment",
                        ready: !sending && !store.busy.contains(key) && !body.isEmpty, problem: problem) {
            sending = true
            Task {
                defer { sending = false }
                if await store.change(.comment(ref: key.ref, body: body), for: key) {
                    store.commentDrafts[key] = nil
                    dismiss()
                } else {
                    problem = store.failure
                    store.failure = nil
                }
            }
        } content: {
            ForgeTextBox(text: Binding(get: { store.commentDrafts[key] ?? "" }, set: { store.commentDrafts[key] = $0 }),
                         prompt: "Leave a comment", focused: $focused)
        }
        .onCancel { store.commentDrafts[key] = nil }
        .onAppear { focused = true }
    }
}

// MARK: Parts

/// A sheet's frame: the close button and the title in the bar, the content, then the one primary
/// button (grey until it can act).
struct ForgeSheetFrame<Content: View>: View {
    let title: String
    let action: String
    let ready: Bool
    let problem: String?
    let submit: () -> Void
    @ViewBuilder let content: () -> Content
    /// What Cancel throws away besides closing.
    var discard: () -> Void = {}
    @Environment(\.dismiss) private var systemDismiss
    @Environment(\.columnSheetClose) private var columnClose
    private func dismiss() { if let columnClose { columnClose() } else { systemDismiss() } }
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        if columnClose != nil {
            // Drawn over a column (`ForgeSheetPresenter`): a navigation stack here would nest in the page's own and take its place.
            VStack(spacing: 0) {
                ZStack {
                    Text(title).font(.shBar(.title)).foregroundStyle(Color.sh.textPrimary)
                    HStack {
                        closeButton
                        Spacer(minLength: 0)
                    }
                }
                .padding(.horizontal, MobileLayout.gutter)
                .frame(minHeight: SH.Height.touch + SH.Space.m)
                page
            }
            .background(Color.sh.bgWindow)
        } else {
            NavigationStack {
                page
                    .navigationTitle(title)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { closeButton } }
            }
            // Over the page, which shows above it (MobilePRReview, MobilePRMerge).
            .presentationDetents(sizeClass == .regular ? [.large] : [.fraction(MobileLayout.forgeSheetFraction), .large])
            .presentationDragIndicator(.visible)
            .presentationBackground(Color.sh.bgWindow)
        }
    }

    func onCancel(_ discard: @escaping () -> Void) -> Self {
        var frame = self
        frame.discard = discard
        return frame
    }

    private var closeButton: some View {
        Button("Cancel", systemImage: "xmark") {
            discard()
            dismiss()
        }.labelStyle(.iconOnly).tint(Color.sh.textPrimary)
    }

    private var page: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: MobileLayout.blockSpacing) {
                if let problem {
                    SHBanner(.failed, title: problem)
                }
                content()
            }
            .padding(.horizontal, MobileLayout.gutter)
            .padding(.vertical, SH.Space.m)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Color.sh.bgWindow)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            Button(action, action: submit)
                .buttonStyle(.shTouchPrimary)
                .disabled(!ready)
                .padding(.horizontal, MobileLayout.gutter)
                .padding(.top, SH.Space.m)
                .padding(.bottom, SH.Space.xs)
        }
    }
}

/// The text a review or comment sends, in a raised card that grows with it.
struct ForgeTextBox: View {
    @Binding var text: String
    let prompt: String
    var focused: FocusState<Bool>.Binding

    var body: some View {
        TextField(prompt, text: $text, prompt: Text(prompt).foregroundStyle(Color.sh.textTertiary), axis: .vertical)
            .font(.shSans(MobileLayout.touchBodyFont))
            .foregroundStyle(Color.sh.textPrimary)
            .tint(Color.sh.textPrimary)
            .focused(focused)
            .lineLimit(4...)
            .padding(.horizontal, MobileLayout.gutter)
            .padding(.vertical, SH.Space.l)
            .frame(maxWidth: .infinity, minHeight: MobileLayout.forgeEditorMinHeight, alignment: .topLeading)
            .shCard(radius: MobileLayout.touchCardRadius, lift: true)
            .onChange(of: text) { _, new in
                if new.count > ForgeLimits.bodyCharacters { text = String(new.prefix(ForgeLimits.bodyCharacters)) }
            }
    }
}

/// One of a sheet's choices (Comment, Approve, Squash and merge): its title over a subtitle; the
/// chosen one is filled.
struct ForgeChoiceRow: View {
    let title: String
    let subtitle: String?
    let selected: Bool
    let choose: () -> Void

    var body: some View {
        Button(action: choose) {
            VStack(alignment: .leading, spacing: SH.Space.xxs) {
                Text(title).font(.shSans(MobileLayout.touchBodyFont, selected ? .semibold : .medium)).foregroundStyle(Color.sh.textPrimary)
                if let subtitle {
                    Text(subtitle).font(.shSans(MobileLayout.touchDetailFont)).foregroundStyle(Color.sh.textSecondary)
                }
            }
            .padding(.horizontal, MobileLayout.gutter)
            .padding(.vertical, SH.Space.m + SH.Space.xxs)
            .frame(maxWidth: .infinity, minHeight: MobileLayout.touchRowHeight, alignment: .leading)
            .background(selected ? Color.sh.bgSelected : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

/// A switch row with an optional subtitle.
struct ForgeSwitchRow: View {
    let title: String
    let subtitle: String?
    @Binding var isOn: Bool

    var body: some View {
        CommitOptionRow(title: title, detail: subtitle, isOn: $isOn)
    }
}
