import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// One review per agent, kept while the app runs, so leaving the changes and coming back keeps
/// the scope, comments, viewed marks and folds (as the Mac keeps an open review's session).
///
/// Memory is bounded across reviews: the `retainedReviews` most recently shown keep their hunks
/// and colored text off screen, within `offscreenBudget` between them; the rest let them go
/// (`ReviewStore.shed`, the reviewer's own marks stay) and fetch them again when shown. A review
/// on screen in any window keeps all.
@MainActor
@Observable
final class ReviewStores {
    static let shared = ReviewStores()

    /// How many reviews off screen keep what they fetched, and how much they may hold between
    /// them (`ReviewStore.retainedCost`).
    static let retainedReviews = 2
    static let offscreenBudget = 16 << 20

    @ObservationIgnored private var stores: [AgentRef: ReviewStore] = [:]
    @ObservationIgnored private var forgottenHosts: Set<UUID> = []
    /// Reviews by when they were last shown, most recent last.
    @ObservationIgnored private var recent: [AgentRef] = []

    func forget(host: UUID) {
        forgottenHosts.insert(host)
        for (ref, store) in stores where ref.host == host { store.forget() }
        stores = stores.filter { $0.key.host != host }
        recent.removeAll { $0.host == host }
    }

    /// A review screen came on screen (`reviewViewer`).
    func appeared(_ ref: AgentRef) {
        store(for: ref).viewers += 1
        recent.removeAll { $0 == ref }
        recent.append(ref)
        trim()
    }

    /// A review screen left; past the retained few, reviews no one shows let their data go.
    func disappeared(_ ref: AgentRef) {
        guard let store = stores[ref] else { return }
        store.viewers = max(0, store.viewers - 1)
        if store.viewers == 0 { store.left() }
        trim()
    }

    func trim() {
        let shed = ReviewRetention.overflow(recent: recent, keep: Self.retainedReviews, budget: Self.offscreenBudget,
                                            cost: { stores[$0]?.retainedCost ?? 0 }, shown: { (stores[$0]?.viewers ?? 0) > 0 })
        for ref in shed { stores[ref]?.shed() }
    }

    func store(for ref: AgentRef) -> ReviewStore {
        if forgottenHosts.contains(ref.host) { return ReviewStore(ref: ref) }
        if let store = stores[ref] { return store }
        let store = ReviewStore(ref: ref)
        // Data landing off screen (a fetch that outlived its screen) counts against the budget.
        store.onGrew = { [weak self] in self?.trim() }
        stores[ref] = store
        return store
    }
}

/// Where one window is in a thread's review: two windows on the same thread don't drive each other. What was loaded and what
/// the reviewer marked is `ReviewStore`'s, shared by every window.
@MainActor
@Observable
final class ReviewPresentation {
    /// iPad: beside the thread or full screen.
    var padLayout: ReviewStore.PadLayout = .docked
    /// Beside the thread: a file's diff rather than the file list.
    var showsFile = false
    /// The base picker is open (the phone's sheet, the iPad's popover).
    var pickingBase = false
    /// The file Next file has reached in the pushed diff opened at `path`, whose route keeps naming the file it was opened at.
    struct Step: Equatable {
        let path: String
        let fileID: String
    }
    var step: Step?
}

/// A window's review presentations (`MobileNavigator.reviewPresentation`).
@MainActor
final class ReviewPresentations {
    private var states: [AgentRef: ReviewPresentation] = [:]

    func state(for ref: AgentRef) -> ReviewPresentation {
        if let state = states[ref] { return state }
        let state = ReviewPresentation()
        states[ref] = state
        return state
    }

    func forget(host: UUID) { states = states.filter { $0.key.host != host } }
}

/// An agent's review on this device (MobileChanges, MobileDiff, iPadReview, iPadReviewSplit):
/// what the host's Changes engine compares (`changes.v1`: a scope, its files, each file's hunks
/// fetched when it is drawn), or on an older host the working tree's (or the PR's) whole diff;
/// the reviewer's line comments, viewed and collapsed files, folds, and the line being
/// commented on. Send to agent sends the comments as the agent's next turn and the review starts
/// over. Rows are derived once per change of a file, its folds or its prepared text (syntax
/// colors and word diffs, computed off the main thread); views read them and compare values.
@MainActor
@Observable
final class ReviewStore {
    enum PadLayout: Hashable { case docked, full }
    enum DiffStyle: Hashable { case unified, split }

    struct LineKey: Hashable {
        let fileID: String
        let lineID: Int
    }

    /// What a file shows before or instead of its lines.
    enum FileState: Equatable {
        case loading
        case failed(String)
        /// A fetch was cancelled and nothing took over: not loading, not failed.
        case idle
        case binary
        case noLines(renamed: Bool)
        case lines
    }

    let ref: AgentRef

    // MARK: What is compared

    /// The host answers the Changes engine (`changes.v1`); older hosts review the working tree
    /// or the PR (`pullRequest`) as one diff.
    private(set) var usesChanges = false
    /// Older hosts: the PR's diff rather than the working tree's.
    var pullRequest = false
    /// Older hosts: whether the files hold the PR's diff, and the reference it was diffed against.
    private(set) var filesArePR = false
    private(set) var reference: String?

    private(set) var overview: ChangesOverview? { didSet { deriveMenus() } }
    private(set) var list: ChangesList? { didSet { deriveMenus() } }
    /// The scope the reviewer picked; nil follows the host's default.
    private(set) var pickedScope: ChangesScope?
    /// The picked scope's list has not come: what is on hand is another scope's.
    private(set) var awaitsScope = false
    /// That list's load was cancelled, so nothing is on its way.
    var scopeIdle: Bool { awaitsScope && loadCancelled && !loading }
    private(set) var options = ChangesOptions()
    /// Changed words get a stronger tint (the More menu's Word diffs).
    private(set) var wordDiffs = true
    private(set) var branches: ChangesBranches?
    private(set) var branchesError: String?
    /// The menus, derived once per overview or list.
    private(set) var scopeOptions: [ChangesScopeOption] = []
    private(set) var commitOptions: [ChangesCommitOption] = []
    private(set) var compare: ChangesCompareText?

    private(set) var loading = false
    private(set) var loaded = false
    private(set) var loadError: String?
    /// The last load was cancelled and no newer one took over.
    private var loadCancelled = false
    /// Nothing loaded, nothing in flight, no error: a cancelled load left the review empty. The
    /// screen offers Try again rather than a loading line.
    var loadIdle: Bool { loadCancelled && !loading && !loaded && loadError == nil }
    private(set) var copyingPatch = false
    var copyNotice: String?
    private(set) var failedCopyCommand: Bool?

    // MARK: Files

    /// The files compared, in the host's order: a scope's list, or an older host's diff.
    private(set) var entries: [ChangesFile] = [] { didSet { derive() } }
    /// Each file's hunks once they arrive (all at once from an older host).
    private(set) var diffs: [String: DiffFile] = [:]
    /// Each loaded file's lines, syntax colored with their changed words tinted.
    private(set) var texts: [String: [Int: AttributedString]] = [:]
    private(set) var fileErrors: [String: String] = [:]
    /// Files the host cut short.
    private(set) var truncated: Set<String> = []
    /// Files drawn folded in the iPad's stacked review: viewed ones fold away.
    private(set) var collapsed: Set<String> = []

    private(set) var comments: [ReviewComment] = [] { didSet { derive() } }
    private(set) var viewed: Set<String> = [] { didSet { derive() } }

    /// The file list's rows and the review's totals, derived with each change.
    private(set) var summaries: [ReviewFileSummary] = []
    private(set) var totals = ReviewTotals(files: 0, added: 0, removed: 0, viewed: 0)
    /// Comments by file, then line, so a line finds its comment without a scan.
    private(set) var commentsByFile: [String: [Int: ReviewComment]] = [:]
    /// Unchanged lines the reader opened, by file (old line numbers), kept across reloads.
    private(set) var revealed: [String: IndexSet] = [:]

    /// The line being commented on, as the comment there or one with no text yet: it names its
    /// line by side, number and text, so a reload moves it with the comments (`reanchor`).
    private var selected: ReviewComment?
    var selection: LineKey? { selected.map { LineKey(fileID: $0.fileID, lineID: $0.lineID) } }
    /// The comment as written so far.
    var draft = ""

    /// iPad: the file shown. `diffStyle` is the reviewer's choice; nil draws split where the diff
    /// is wide enough and unified where it is not.
    var diffStyle: DiffStyle?
    var currentFile: String?
    /// The path a route asked for, until a file in the list answers to it.
    @ObservationIgnored private var pendingFocus: String?

    private(set) var submitting = false
    var actionError: String?

    /// Review screens showing this review now, across windows (`ReviewStores.appeared`).
    @ObservationIgnored var viewers = 0
    /// Bumped when fetched data is let go: a reply that started before it is not kept.
    @ObservationIgnored private var epoch = 0
    /// What each shown file's hunks and prepared text cost (`retainedCost`).
    @ObservationIgnored private var diffCosts: [String: Int] = [:]
    @ObservationIgnored private var textCosts: [String: Int] = [:]
    /// Told when data lands while no screen shows the review, so the retained total is checked.
    @ObservationIgnored var onGrew: (() -> Void)?

    /// Everything this review holds that it can fetch again: the shown files' hunks and colored
    /// text, the rows derived from them, and the cached hunks of other revisions (counted again
    /// where they are the shown ones too, so the total never undercounts). Cached rows only ever
    /// hold the shown hunks' and text's strings (each goes when they are replaced), so a row adds
    /// its own share alone.
    var retainedCost: Int {
        let rows = (unifiedCache.values.map(\.rows.count) + splitCache.values.map(\.rows.count)).reduce(0, +)
        return diffCosts.values.reduce(0, +) + textCosts.values.reduce(0, +) + diffCache.cost + rows * Self.rowCost
    }

    /// A derived row's own share (its ids and numbers; its text is the prepared text's).
    static let rowCost = 160

    /// The cached hunks of other revisions and options, for checks.
    var cachedDiffs: Int { diffCache.count }
    /// Files whose drawn rows are cached, for checks.
    var cachedRowFiles: Int { unifiedCache.count + splitCache.count }

    private func grew() {
        if viewers == 0 { onGrew?() }
    }

    /// The most fetched hunks kept across revisions, scopes and options, in UTF-8 bytes of
    /// their lines (with a per-line allowance).
    static let diffCacheBudget = 8 << 20

    @ObservationIgnored private weak var hosts: MobileHosts?
    @ObservationIgnored private let request: (RemoteHostClient, AgentID, RemoteAgentQuery) async throws -> RemoteAgentResult
    typealias PrepareText = @Sendable (DiffFile, ReviewTextPalette, Bool) -> [Int: AttributedString]
    @ObservationIgnored private let prepareText: PrepareText
    @ObservationIgnored private var loadID = UUID()
    /// `overview` answers the newest load that asked for one: false from when a load asks until its reply is taken.
    @ObservationIgnored private var overviewIsCurrent = false
    /// The connection and side the files were loaded for; nil once they may be out of date (the
    /// last screen showing them left), so showing the review again loads what is there now.
    @ObservationIgnored private var loadedKey: LoadKey?
    /// Hunks by the revision and options they came from: never stale, so switching back to a
    /// scope whose trees did not move costs no request.
    @ObservationIgnored private var diffCache = ReviewCostCache<FileKey, ChangesFileDiff>(budget: ReviewStore.diffCacheBudget)
    @ObservationIgnored private var fileLoads: [String: UUID] = [:]
    /// Files whose last fetch was cancelled with no newer one: `state(of:)` is `.idle`.
    private(set) var cancelledFiles: Set<String> = []
    /// The branch list's request, and whether its last one was cancelled (`branchesIdle`).
    @ObservationIgnored private var branchesRequest: UUID?
    private var branchesCancelMark = false
    private var branchesOutstanding = 0
    /// A cancelled branch list with no other request still running: idle, offers Try again.
    var branchesCancelled: Bool { branchesCancelMark && branchesOutstanding == 0 }
    @ObservationIgnored private var textLoads: [String: (id: UUID, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var wantedFiles: Set<String> = []
    @ObservationIgnored private var listOptions: ChangesOptions?
    /// Files asked for whole (a gap row tapped): their unchanged lines come with the hunks.
    @ObservationIgnored private var wholeFiles: Set<String> = []
    @ObservationIgnored private var fileVersions: [String: Int] = [:]
    @ObservationIgnored private var unifiedCache: [String: CachedRows<ReviewUnifiedRow>] = [:]
    @ObservationIgnored private var splitCache: [String: CachedRows<ReviewSplitDisplayRow>] = [:]

    private struct LoadKey: Equatable {
        let session: UUID?
        let pullRequest: Bool
    }

    private struct FileKey: Hashable {
        let revision: ChangesRevision
        let path: String
        let oldPath: String?
        let scope: ChangesScope
        let options: ChangesOptions
    }

    private struct CachedRows<Row> {
        let version: Int
        let revealed: IndexSet
        let gaps: Bool
        let rows: [Row]
    }

    init(ref: AgentRef, prepareText: @escaping PrepareText = { ReviewText.prepare($0, palette: $1, words: $2) },
         request: @escaping (RemoteHostClient, AgentID, RemoteAgentQuery) async throws -> RemoteAgentResult = {
             try await $0.agentQuery(agentID: $1, query: $2)
         }) {
        self.ref = ref
        self.request = request
        self.prepareText = prepareText
    }

    func forget() {
        hosts = nil
        loadID = UUID()
        epoch &+= 1
        resetFiles()
        diffCache.removeAll()
        unifiedCache = [:]
        splitCache = [:]
        wantedFiles = []
        comments = []
        entries = []
        list = nil
        overview = nil
        overviewIsCurrent = false
        clearSelection()
    }

    /// Off screen and past the retained few: lets go of what can be fetched again (hunks,
    /// colored text, rows, cached revisions) and of any fetch under way, keeping what the
    /// reviewer made (comments, the draft, viewed and collapsed files, unfolded runs, the scope
    /// and options, the file list). Shown again, it loads as after a new connection.
    func shed() {
        guard loadedKey != nil || !diffs.isEmpty || !texts.isEmpty || diffCache.count > 0 || loading
              || !fileLoads.isEmpty || !textLoads.isEmpty || !unifiedCache.isEmpty || !splitCache.isEmpty else { return }
        loadID = UUID()
        epoch &+= 1
        loading = false
        loadedKey = nil
        diffs = [:]
        texts = [:]
        diffCosts = [:]
        textCosts = [:]
        fileErrors = [:]
        truncated = []
        fileLoads = [:]
        cancelledFiles = []
        cancelTextLoads()
        wantedFiles = []
        unifiedCache = [:]
        splitCache = [:]
        diffCache.removeAll()
        for id in fileVersions.keys { fileVersions[id, default: 0] &+= 1 }
    }

    /// The last screen showing the review left: what it holds stays to draw at once, and the
    /// next screen checks it against the host (`loadIfNeeded`).
    func left() {
        loadedKey = nil
    }

    /// The agent's latest turn changed while the review is on screen: one that ended, was undone
    /// or redone loads the scope again where it can change it, as the Mac's pane does.
    func turnChanged(from old: ChangesTurn?, to turn: ChangesTurn?) {
        // What the reviewer picked, before its list has come: sending comments picks Last turn while the old scope is still shown.
        guard usesChanges, let turn, turn.settled(since: old), (pickedScope ?? scope)?.followsTurns == true else { return }
        refresh()
    }

    // MARK: Loading

    /// Loads unless the files on hand came from this connection and side, with the review on
    /// screen since.
    func loadIfNeeded(hosts: MobileHosts) async {
        guard LoadKey(session: hosts.host(ref.host)?.session, pullRequest: pullRequest) != loadedKey || loadError != nil else { return }
        await load(hosts: hosts)
    }

    /// Loads what the review compares; a later load wins over an earlier one.
    func load(hosts: MobileHosts) async {
        self.hosts = hosts
        guard let host = hosts.host(ref.host), host.connectedClient != nil else {
            loadFailed(hosts.host(ref.host).map { "\($0.name) is offline." } ?? "This host was forgotten.")
            return
        }
        usesChanges = host.supports(RemoteProtocol.changesCapability)
        let id = UUID()
        loadID = id
        loading = true
        loadError = nil
        loadCancelled = false
        defer { if loadID == id { loading = false } }
        if usesChanges {
            await loadChanges(id: id, host: host)
        } else {
            await loadWorkingTree(id: id, host: host)
        }
    }

    /// An older host's working tree (or PR) as one diff.
    private func loadWorkingTree(id: UUID, host: MobileHost) async {
        let pullRequest = pullRequest
        do {
            let (files, reference) = try remoteReviewFiles(try await query(.review(pullRequest: pullRequest)))
            guard loadID == id else { return }
            if filesArePR != pullRequest { revealed = [:] }
            self.reference = reference
            filesArePR = pullRequest
            let next = Dictionary(files.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let same = Set(next.filter { diffs[$0.key] == $0.value }.keys)
            resetFiles(keeping: same)
            diffs = next
            diffCosts = next.mapValues { Self.cost(ChangesFileDiff(file: $0)) }
            for (id, file) in next where !same.contains(id) { reanchor(in: file) }
            awaitsScope = false
            entries = files.map(ChangesFile.init(listing:))
            resolveFocus()
            loaded = true
            noteLoaded(host)
            for id in wantedFiles { ensure(id) }
            // A whole diff that lands after its screen left counts against the budget at once.
            grew()
        } catch is CancellationError {
            // The screen left or a newer load took over: not a failure, and the files on hand stay.
            if loadID == id { loadCancelled = true }
        } catch {
            guard loadID == id else { return }
            loadFailed(reviewErrorText(error))
        }
    }

    /// The diff on hand stays under the error, unless it is another scope's than the one asked for: then the error stands alone,
    /// as on the Mac. The comments stay either way.
    private func loadFailed(_ message: String) {
        loadError = message
        guard awaitsScope, loaded else { return }
        list = nil
        resetFiles()
        entries = []
        loaded = false
    }

    /// The scope's list, with the overview (the scope menu, the default scope) alongside it. A
    /// review nobody pointed anywhere opens where the host says: Branch for a worktree agent.
    /// `keepingOverview`: only the diff's options changed, which the overview ignores, so a current one is not asked for again.
    private func loadChanges(id: UUID, host: MobileHost, keepingOverview: Bool = false) async {
        let agent = host.agent(ref.agent)
        let options = options
        let guess = pickedScope ?? defaultScope ?? (agent?.worktreeBase != nil ? .branch(base: nil) : .uncommitted)
        let asksOverview = !(keepingOverview && overviewIsCurrent)
        if asksOverview { overviewIsCurrent = false }
        async let overviewReply = asksOverview ? try? query(.changesOverview()) : nil
        do {
            let list = try await changesList(guess, options: options)
            guard loadID == id else { return }
            let read = await filesOnHand(at: list, options: options)
            try Task.checkCancellation()
            guard loadID == id else { return }
            apply(list, options: options, read: read)
            noteLoaded(host)
        } catch is CancellationError {
            // The screen left or a newer load took over: not a failure, and the files on hand stay.
            if loadID == id { loadCancelled = true }
        } catch {
            guard loadID == id else { return }
            loadFailed(reviewErrorText(error))
        }
        if case .changesOverview(let overview)? = await overviewReply, loadID == id {
            self.overview = overview
            overviewIsCurrent = true
            // The default differs from the guess: show what it would have opened on.
            if pickedScope == nil, missingBase == nil, let scope = defaultScope, scope.kind != guess.kind,
               let list = try? await changesList(scope, options: options), loadID == id {
                apply(list, options: options)
            }
        }
        if loadID == id, missingBase != nil { showMissingBase() }
    }

    /// The base to compare with is not on the host: the screen says so, over no files and no failure.
    private func showMissingBase() {
        list = nil
        resetFiles()
        entries = []
        loadError = nil
        awaitsScope = false
        loaded = true
    }

    private func changesList(_ scope: ChangesScope, options: ChangesOptions) async throws -> ChangesList {
        guard case .changesList(let list) = try await query(.changesList(scope: scope, options: options)) else {
            throw RemoteReviewError.unexpectedReply
        }
        return list
    }

    /// What was loaded is current for as long as a screen shows it.
    private func noteLoaded(_ host: MobileHost) {
        loadedKey = viewers > 0 ? LoadKey(session: host.session, pullRequest: pullRequest) : nil
    }

    /// The files on hand, read again where a reload of the same scope moved: they land with its
    /// list in one step, so the reader keeps their place and never sees the diff empty out.
    private func filesOnHand(at list: ChangesList, options: ChangesOptions) async -> [FileKey: ChangesFileDiff] {
        guard let shown = self.list, shown.scope == list.scope, shown.revision != list.revision, listOptions == options else { return [:] }
        let keys = list.files.filter { diffs[$0.id] != nil && !$0.isBinary }.map { fileKey($0, list: list) }
        return await withTaskGroup(of: (FileKey, ChangesFileDiff)?.self) { group in
            var pending = keys.makeIterator()
            func next() {
                guard let key = pending.next() else { return }
                group.addTask { @MainActor in
                    guard case .changesFile(let diff)? = try? await self.query(.changesFile(revision: key.revision, path: key.path, oldPath: key.oldPath,
                                                                                            options: key.options)) else { return nil }
                    return (key, diff)
                }
            }
            // As many at once as the Mac asks for.
            for _ in 0..<4 { next() }
            var read: [FileKey: ChangesFileDiff] = [:]
            while let result = await group.next() {
                if let (key, diff) = result { read[key] = diff }
                next()
            }
            return read
        }
    }

    /// Shows `list`: its files, with the hunks `read` or already fetched for its revision. A file
    /// whose hunks did not change keeps its colors and rows.
    private func apply(_ list: ChangesList, options: ChangesOptions, read: [FileKey: ChangesFileDiff] = [:]) {
        let moved = list.revision != self.list?.revision || list.scope != self.list?.scope || listOptions != options
        if list.scope != self.list?.scope {
            revealed = [:]
            wholeFiles = []
        }
        self.list = list
        listOptions = options
        if moved {
            for (key, diff) in read { diffCache.insert(diff, cost: Self.cost(diff), for: key) }
            var next: [String: ChangesFileDiff] = [:]
            for file in list.files {
                let key = fileKey(file, list: list)
                next[file.id] = read[key] ?? diffCache.value(for: key)
            }
            let same = Set(next.filter { diffs[$0.key] == $0.value.file && truncated.contains($0.key) == $0.value.truncated }.keys)
            resetFiles(keeping: same)
            for (id, diff) in next where !same.contains(id) { setDiff(diff, for: id) }
        }
        // A file with a half-written comment that comes back into the diff is shown again: the words are in it.
        if pendingFocus == nil, !draft.isEmpty, let id = selected?.fileID, entry(id) == nil, list.files.contains(where: { $0.id == id }) {
            currentFile = id
        }
        awaitsScope = false
        if entries != list.files { entries = list.files }
        resolveFocus()
        loaded = true
        wantedFiles.formIntersection(Set(list.files.map(\.id)))
        for id in wantedFiles { ensure(id) }
    }

    /// Lets go of every file's hunks and what was drawn from them, but for the files in `kept`.
    private func resetFiles(keeping kept: Set<String> = []) {
        diffs = diffs.filter { kept.contains($0.key) }
        texts = texts.filter { kept.contains($0.key) }
        diffCosts = diffCosts.filter { kept.contains($0.key) }
        textCosts = textCosts.filter { kept.contains($0.key) }
        fileErrors = [:]
        truncated.formIntersection(kept)
        fileLoads = [:]
        cancelledFiles = []
        for (id, load) in textLoads where !kept.contains(id) { load.task.cancel() }
        textLoads = textLoads.filter { kept.contains($0.key) }
        // Rows hold their lines' text and colors: they go with the hunks they were drawn from.
        unifiedCache = unifiedCache.filter { kept.contains($0.key) }
        splitCache = splitCache.filter { kept.contains($0.key) }
        for id in fileVersions.keys where !kept.contains(id) { fileVersions[id, default: 0] &+= 1 }
    }

    /// `file`'s lines were fetched again: its comments, and the one being written, follow the
    /// lines they were written on.
    private func reanchor(in file: DiffFile) {
        var moved = ChangesRows.reanchor(comments + (selected.map { [$0] } ?? []), in: file, detaches: true)
        if selected != nil, let last = moved.popLast(), last != selected { selected = last }
        if moved != comments { comments = moved }
    }

    /// Asks the host for the scope's files again (Refresh).
    @discardableResult
    func refresh() -> Task<Void, Never>? {
        guard let hosts else { return nil }
        return Task { await load(hosts: hosts) }
    }

    // MARK: Scope

    /// The scope on screen, or the one on its way.
    var scope: ChangesScope? { list?.scope ?? pickedScope ?? defaultScope }

    /// The base the worktree or its space names, as worktree creation uses it (`Agent.changesBase`).
    var basePreference: String? {
        guard let state = hosts?.host(ref.host)?.state else { return nil }
        return state.agents.first { $0.id == ref.agent }?.changesBase(in: state)
    }

    private var defaultScope: ChangesScope? { overview.map { changesDefaultScope($0, preference: basePreference) } }

    /// The base this review needs and the host doesn't have; nil while another comparison is picked.
    var missingBase: String? {
        guard usesChanges, let overview, (pickedScope ?? defaultScope) == .branch(base: nil) else { return nil }
        return changesMissingBase(overview, preference: basePreference)
    }

    /// The way back from a picked comparison: it changes what is compared, nothing on the host.
    var comparisonReset: ChangesComparisonReset? {
        usesChanges ? changesComparisonReset(scope, overview: overview, preference: basePreference) : nil
    }

    /// The branch the files are compared with, or the missing one they would be; nil outside a branch comparison.
    var comparedBase: String? { scope?.kind == .branch ? missingBase ?? base : nil }

    /// The base branch compared with another: its commits are already made.
    var reviewsBase: Bool { comparisonReset?.onBase == true }

    /// "Branch · vs main", "Last turn"; an older host's "working tree vs HEAD".
    var scopeTitle: String {
        if usesChanges { return list?.title ?? scope.map { changesTitle(scope: $0, comparison: nil) } ?? "Changes" }
        return reviewScopeText(pullRequest: filesArePR, reference: reference)
    }

    /// The base Branch compares against now.
    var base: String? {
        if case .branch(let base)? = list?.scope { return base ?? list?.comparison.base }
        if case .branch(let base)? = pickedScope { return base }
        return overview?.defaultBase
    }

    /// Shows `scope`; the files, comments and viewed marks of the scope left behind stay only
    /// where the new one lists the same file.
    func pick(_ scope: ChangesScope) {
        pickedScope = scope
        awaitScope()
        reloadList()
    }

    /// Compares Branch against `base`.
    func pickBase(_ base: String) { pick(.branch(base: base)) }

    /// A thread row's Review Uncommitted Changes or Review PR Changes: that scope on a Changes host, the working tree's or
    /// the PR's diff on an older one. A review already on screen reloads.
    func show(_ scope: ChangesScope) {
        pullRequest = scope == .pullRequest
        // Asked for again after it failed to load, it is tried again.
        guard pickedScope != scope || loadError != nil || scopeIdle else { return }
        pickedScope = scope
        awaitScope()
        // A load under way is for the scope left behind.
        loadID = UUID()
        loadedKey = nil
        // Off screen, the review loads as it is shown.
        if viewers > 0 { refresh() }
    }

    /// The picked scope's list is on its way, unless it is the one on hand, which stays if this load fails. A file still waited
    /// for belonged to the scope left behind.
    private func awaitScope() {
        awaitsScope = usesChanges ? list == nil || list?.scope != pickedScope : filesArePR != pullRequest
        pendingFocus = nil
        loadCancelled = false
    }

    /// A changes card's Review: the turn it ended.
    func show(turn id: UUID) { show(.turn(id: id)) }

    private func reloadList(keepingOverview: Bool = false) {
        guard let hosts, let host = hosts.host(ref.host) else { return }
        let id = UUID()
        loadID = id
        loading = true
        loadError = nil
        loadCancelled = false
        Task {
            defer { if loadID == id { loading = false } }
            await loadChanges(id: id, host: host, keepingOverview: keepingOverview)
        }
    }

    /// The base picker's branches, once per review.
    func loadBranches() async {
        guard usesChanges, branches == nil else { return }
        let id = UUID()
        branchesRequest = id
        branchesCancelMark = false
        branchesOutstanding += 1
        defer { branchesOutstanding -= 1 }
        do {
            guard case .changesBranches(let branches) = try await query(.changesBranches()) else { throw RemoteReviewError.unexpectedReply }
            self.branches = branches
            branchesError = nil
            branchesCancelMark = false
        } catch is CancellationError {
            if branchesRequest == id { branchesCancelMark = true }
        } catch {
            branchesError = reviewErrorText(error)
        }
    }

    func setIgnoreWhitespace(_ on: Bool) {
        guard options.ignoreWhitespace != on else { return }
        options.ignoreWhitespace = on
        resetFiles()
        reloadList(keepingOverview: true)
    }

    func setFullFiles(_ on: Bool) {
        guard options.fullFiles != on else { return }
        options.fullFiles = on
        resetFiles()
        reloadList(keepingOverview: true)
    }

    func setWordDiffs(_ on: Bool) {
        guard wordDiffs != on else { return }
        wordDiffs = on
        texts = [:]
        textCosts = [:]
        unifiedCache = [:]
        splitCache = [:]
        cancelTextLoads()
        for id in diffs.keys {
            fileVersions[id, default: 0] &+= 1
            prepare(id)
        }
    }

    /// The scope's diff as a patch `git apply` takes.
    func copyPatch(command: Bool) async {
        guard !copyingPatch else { return }
        copyingPatch = true
        copyNotice = "Loading patch…"
        failedCopyCommand = nil
        defer { copyingPatch = false }
        do {
            let patch = try await patch()
            UIPasteboard.general.string = command ? changesApplyCommand(patch) : patch
            copyNotice = command ? "Command copied" : "Patch copied"
        } catch is CancellationError {
            copyNotice = nil
        } catch {
            copyNotice = reviewErrorText(error)
            failedCopyCommand = command
        }
    }

    func patch() async throws -> String {
        guard let revision = list?.revision else { throw RemoteReviewError.notReady }
        guard case .changesPatch(let text, let truncated) = try await query(.changesPatch(revision: revision, options: options)) else {
            throw RemoteReviewError.unexpectedReply
        }
        guard !truncated else { throw RemoteReviewError.rejected(changesPatchTooBig) }
        return text
    }

    private func deriveMenus() {
        let options = overview.map { changesScopeOptions($0, selected: scope, base: base) } ?? []
        if options != scopeOptions { scopeOptions = options }
        let commits = overview.map { changesCommitOptions($0, selected: scope) } ?? []
        if commits != commitOptions { commitOptions = commits }
        let compare = list.map(changesCompareText)
        if compare != self.compare { self.compare = compare }
    }

    // MARK: Files

    func entry(_ id: String?) -> ChangesFile? {
        guard let id else { return nil }
        return entries.first { $0.id == id }
    }

    /// The file a path names (a tool call's path, a route's): exact, then by its end.
    func entry(matching path: String?) -> ChangesFile? {
        guard let path, !path.isEmpty else { return nil }
        if let exact = entries.first(where: { $0.path == path || $0.oldPath == path }) { return exact }
        return entries.first { path.hasSuffix("/" + $0.path) || $0.path.hasSuffix("/" + path) }
    }

    func diff(_ id: String?) -> DiffFile? { id.flatMap { diffs[$0] } }

    func state(of id: String) -> FileState {
        if let diff = diffs[id] {
            if diff.isBinary { return .binary }
            return diff.hunks.isEmpty ? .noLines(renamed: diff.isRenamed) : .lines
        }
        if let error = fileErrors[id] { return .failed(error) }
        if entry(id)?.isBinary == true, usesChanges { return .binary }
        if cancelledFiles.contains(id), fileLoads[id] == nil { return .idle }
        return .loading
    }

    /// Shows the file `path` names once the list has it (the changes card's file, an edit line).
    func focus(_ path: String?) {
        guard let path else { return }
        pendingFocus = path
        resolveFocus()
    }

    /// Waits for the picked scope's list: the one on hand can hold a file whose path only ends the same.
    private func resolveFocus() {
        guard !awaitsScope else { return }
        if let path = pendingFocus, let match = entry(matching: path) {
            pendingFocus = nil
            if currentFile != match.id { currentFile = match.id }
        } else if entry(currentFile) == nil, currentFile != entries.first?.id {
            currentFile = entries.first?.id
        }
    }

    func index(of fileID: String) -> Int? { entries.firstIndex { $0.id == fileID } }

    /// The file after `fileID`, wrapping to the first; nil with one file or none.
    func entry(after fileID: String) -> ChangesFile? {
        guard entries.count > 1, let index = index(of: fileID) else { return nil }
        return entries[(index + 1) % entries.count]
    }

    /// Fetches a file's hunks (and prepares its text) unless it has them or is fetching them.
    @discardableResult
    func ensure(_ id: String) -> Task<Void, Never>? {
        wantedFiles.insert(id)
        if diffs[id] != nil {
            prepare(id)
            return nil
        }
        guard usesChanges, listOptions == options, let list, let file = entry(id), !file.isBinary, fileLoads[id] == nil else { return nil }
        let requestID = UUID()
        fileLoads[id] = requestID
        let key = fileKey(file, list: list)
        let epoch = epoch
        return Task { await loadFile(file, key: key, requestID: requestID, epoch: epoch) }
    }

    private func fileKey(_ file: ChangesFile, list: ChangesList) -> FileKey {
        var options = options
        if wholeFiles.contains(file.id) { options.fullFiles = true }
        return FileKey(revision: list.revision, path: file.path, oldPath: file.oldPath, scope: list.scope, options: options)
    }

    /// `started` is the epoch the fetch was asked for in: a shed or a forget since then, or
    /// another fetch for the file, and it neither asks nor keeps anything.
    private func loadFile(_ file: ChangesFile, key: FileKey, requestID: UUID, epoch started: Int) async {
        defer { if fileLoads[file.id] == requestID { fileLoads[file.id] = nil } }
        func owned() -> Bool { hosts != nil && epoch == started && fileLoads[file.id] == requestID }
        func isCurrent() -> Bool {
            guard owned(), let list, let current = entry(file.id), listOptions == options else { return false }
            return fileKey(current, list: list) == key
        }
        guard owned() else { return }
        cancelledFiles.remove(file.id)
        do {
            let reply = try await query(.changesFile(revision: key.revision, path: file.path, oldPath: file.oldPath, options: key.options))
            guard case .changesFile(let diff) = reply else { throw RemoteReviewError.unexpectedReply }
            guard owned() else { return }
            diffCache.insert(diff, cost: Self.cost(diff), for: key)
            guard isCurrent() else { return }
            setDiff(diff, for: file.id)
        } catch is CancellationError {
            guard owned() else { return }
            wholeFiles.remove(file.id)
            cancelledFiles.insert(file.id)
        } catch {
            guard isCurrent() else { return }
            // A gap that failed to open asks again on its next tap. The lines on hand stay, so the notice says why.
            let opening = wholeFiles.remove(file.id) != nil
            if opening, diffs[file.id] != nil {
                copyNotice = "Couldn’t read the changes: \(reviewErrorText(error))"
                failedCopyCommand = nil
            } else {
                fileErrors[file.id] = reviewErrorText(error)
            }
        }
    }

    /// A file's hunks as the cache counts them: their lines' bytes, and an allowance for each.
    static func cost(_ diff: ChangesFileDiff) -> Int {
        diff.file.hunks.reduce(0) { total, hunk in hunk.lines.reduce(total) { $0 + $1.text.utf8.count + 64 } }
    }

    /// Colored text: its characters twice over (runs and attributes), and an allowance a line.
    static func textCost(_ lines: [Int: AttributedString]) -> Int {
        lines.values.reduce(0) { $0 + 2 * $1.characters.count + 128 }
    }

    private func setDiff(_ diff: ChangesFileDiff, for id: String) {
        diffs[id] = diff.file
        diffCosts[id] = Self.cost(diff)
        textCosts[id] = nil
        unifiedCache[id] = nil
        splitCache[id] = nil
        if diff.truncated { truncated.insert(id) } else { truncated.remove(id) }
        fileErrors[id] = nil
        cancelledFiles.remove(id)
        texts[id] = nil
        textLoads.removeValue(forKey: id)?.task.cancel()
        fileVersions[id, default: 0] &+= 1
        reanchor(in: diff.file)
        prepare(id)
        grew()
    }

    /// Opens a fold. Lines between hunks came without the diff, so the file is fetched whole.
    func reveal(_ span: ChangesFoldSpan, in fileID: String) {
        revealed[fileID, default: []].insert(integersIn: span.lines)
        if !span.loaded { loadWhole(fileID) }
    }

    /// Asks for the file whole, so every unchanged line comes with it.
    func loadWhole(_ id: String) {
        guard usesChanges, listOptions == options, !wholeFiles.contains(id), let list, let file = entry(id) else { return }
        copyNotice = nil
        wholeFiles.insert(id)
        wantedFiles.insert(id)
        let requestID = UUID()
        fileLoads[id] = requestID
        let key = fileKey(file, list: list)
        let epoch = epoch
        Task { await loadFile(file, key: key, requestID: requestID, epoch: epoch) }
    }

    /// Whether the file's lines on hand are the whole file's, for checks.
    func isWhole(_ id: String) -> Bool { wholeFiles.contains(id) && fileLoads[id] == nil && diffs[id] != nil }

    /// Whether a gap row can open (the host sends whole files).
    var opensGaps: Bool { usesChanges && !options.fullFiles }

    private func cancelTextLoads() {
        for load in textLoads.values { load.task.cancel() }
        textLoads = [:]
    }

    /// Colors a file's lines and tints its changed words, off the main thread, once.
    private func prepare(_ id: String) {
        guard texts[id] == nil, textLoads[id] == nil, let file = diffs[id], !file.isBinary else { return }
        let requestID = UUID()
        let palette = ReviewTextPalette(Color.sh)
        let words = wordDiffs
        let started = epoch
        let prepareText = prepareText
        let task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let work = Task.detached(priority: .userInitiated) { prepareText(file, palette, words) }
            let lines = await withTaskCancellationHandler {
                await work.value
            } onCancel: {
                work.cancel()
            }
            guard !Task.isCancelled, let self, self.epoch == started,
                  self.textLoads[id]?.id == requestID, self.diffs[id] == file else { return }
            self.textLoads[id] = nil
            self.texts[id] = lines
            self.textCosts[id] = Self.textCost(lines)
            // Rows drawn uncolored hold plain copies: they are drawn again with the colors.
            self.unifiedCache[id] = nil
            self.splitCache[id] = nil
            self.fileVersions[id, default: 0] &+= 1
            self.grew()
        }
        textLoads[id] = (requestID, task)
    }

    func toggleViewed(_ fileID: String) {
        if viewed.contains(fileID) {
            viewed.remove(fileID)
            collapsed.remove(fileID)
        } else {
            viewed.insert(fileID)
            collapsed.insert(fileID)
        }
    }

    func toggleCollapsed(_ fileID: String) {
        if collapsed.contains(fileID) { collapsed.remove(fileID) } else { collapsed.insert(fileID) }
    }

    /// Collapse all, or expand all once every file is collapsed.
    func toggleCollapseAll() {
        collapsed = allCollapsed ? [] : Set(entries.map(\.id))
    }

    var allCollapsed: Bool { !entries.isEmpty && entries.allSatisfy { collapsed.contains($0.id) } }

    /// A file's unified rows with its current folds. With `gaps` (the iPad's) the unchanged lines
    /// between hunks are a fold too; the phone's hunk header stands for them. The same array until
    /// the file, its text or its folds change.
    func unifiedRows(_ fileID: String, gaps: Bool) -> [ReviewUnifiedRow] {
        guard let file = diffs[fileID] else { return [] }
        let revealed = revealed[fileID] ?? []
        // Read before the cache answers: a view that drew the rows uncolored must hear the
        // colors arrive (the cache and its version are invisible to Observation).
        let colors = texts[fileID] ?? [:]
        let version = fileVersions[fileID] ?? 0
        if let cached = unifiedCache[fileID], cached.version == version, cached.revealed == revealed, cached.gaps == gaps { return cached.rows }
        let rows: [ReviewUnifiedRow] = ChangesRows.rows(file, split: false, revealed: revealed, hunkHeads: true).compactMap { row in
            switch row {
            case .hunk(let id, let header): .hunk(id: id, header: header)
            case .line(let line): .line(content(line, id: "\(fileID)\u{0}\(line.id)", colors: colors))
            case .fold(let span, _, _): gaps || span.loaded ? .fold(id: ChangesRows.foldID(fileID: fileID, span: span), span: span) : nil
            case .pair: nil
            }
        }
        unifiedCache[fileID] = CachedRows(version: version, revealed: revealed, gaps: gaps, rows: rows)
        return rows
    }

    /// A file's rows side by side.
    func splitRows(_ fileID: String) -> [ReviewSplitDisplayRow] {
        guard let file = diffs[fileID] else { return [] }
        let revealed = revealed[fileID] ?? []
        let colors = texts[fileID] ?? [:]
        let version = fileVersions[fileID] ?? 0
        if let cached = splitCache[fileID], cached.version == version, cached.revealed == revealed { return cached.rows }
        let rows: [ReviewSplitDisplayRow] = ChangesRows.rows(file, split: true, revealed: revealed).compactMap { row in
            switch row {
            case .pair(let old, let new):
                let id = "\(fileID)\u{0}p\((old ?? new)?.id ?? 0)"
                return .pair(id: id, old: old.map { content($0, id: "\(id)\u{0}o", colors: colors) },
                             new: new.map { content($0, id: "\(id)\u{0}n", colors: colors) })
            case .fold(let span, _, _): return .fold(id: ChangesRows.foldID(fileID: fileID, span: span), span: span)
            case .hunk, .line: return nil
            }
        }
        splitCache[fileID] = CachedRows(version: version, revealed: revealed, gaps: true, rows: rows)
        return rows
    }

    private func content(_ line: DiffLine, id: String, colors: [Int: AttributedString]) -> SHDiffLineContent {
        SHDiffLineContent(id: id, key: line.id, kind: SHDiffLineKind(line.kind), oldNumber: line.oldLine, newNumber: line.newLine,
                          text: colors[line.id] ?? AttributedString(line.text), source: line.text)
    }

    // MARK: Comments

    func comment(fileID: String, lineID: Int) -> ReviewComment? { commentsByFile[fileID]?[lineID] }

    /// Selects a line to comment on, with its comment (if any) as the draft.
    func select(fileID: String, lineID: Int) {
        guard selection != LineKey(fileID: fileID, lineID: lineID) else { return }
        let comment = comment(fileID: fileID, lineID: lineID)
        selected = comment ?? diffs[fileID]?.hunks.lazy.flatMap(\.lines).first { $0.id == lineID }.map { line in
            ReviewComment(fileID: fileID, lineID: lineID, filePath: entry(fileID)?.path ?? fileID, lineNumber: line.newLine ?? line.oldLine ?? 0,
                          marker: line.kind.reviewMarker, content: line.text, text: "")
        }
        draft = comment?.text ?? ""
    }

    /// The file's comments, and the one being written, whose line is gone from the diff: drawn
    /// above its lines on iPad, which lists comments nowhere else.
    func detachedComments(_ fileID: String) -> [ReviewComment] {
        guard let file = diffs[fileID] else { return [] }
        var notes = comments.filter { $0.fileID == fileID }
        if let selected, selected.fileID == fileID, !notes.contains(where: { $0.lineID == selected.lineID }) { notes.append(selected) }
        guard !notes.isEmpty else { return [] }
        let lines = Set(file.hunks.lazy.flatMap(\.lines).map(\.id))
        return notes.filter { !lines.contains($0.lineID) }
    }

    /// The comments, and the one being written, on files the diff no longer lists: still sent, so iPad draws them over the files and
    /// the phone edits them in its list of comments.
    var unlistedComments: [ReviewComment] {
        let listed = Set(entries.map(\.id))
        var notes = comments.filter { !listed.contains($0.fileID) }
        if let selected, !listed.contains(selected.fileID),
           !notes.contains(where: { $0.fileID == selected.fileID && $0.lineID == selected.lineID }) { notes.append(selected) }
        return notes
    }

    /// The draft as a binding, for an editor.
    var draftBinding: Binding<String> {
        Binding(get: { self.draft }, set: { self.draft = $0 })
    }

    func clearSelection() {
        selected = nil
        draft = ""
    }

    /// Moving to another file keeps a half-written comment, as scrolling the Mac's one list does.
    func leaveFile() {
        if draft.isEmpty { clearSelection() }
    }

    /// Saves the draft on the selected line; a blank draft removes its comment.
    func saveDraft() {
        guard var comment = selected else { return }
        comment.text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        comment.createdAt = Date()
        setComment(comment.text.isEmpty ? nil : comment, fileID: comment.fileID, lineID: comment.lineID)
        clearSelection()
    }

    func deleteComment(fileID: String, lineID: Int) {
        setComment(nil, fileID: fileID, lineID: lineID)
        if selection == LineKey(fileID: fileID, lineID: lineID) { clearSelection() }
    }

    /// Replaces (or with nil removes) a line's comment, in one write.
    func setComment(_ comment: ReviewComment?, fileID: String, lineID: Int) {
        var next = comments.filter { $0.fileID != fileID || $0.lineID != lineID }
        if let comment { next.append(comment) }
        comments = next
    }

    /// Discard: every comment not yet sent.
    func discardComments() {
        comments = []
        clearSelection()
    }

    /// "line 16": the number a reader cites for the selected line.
    var selectionLabel: String? { selected.map { "line \($0.lineNumber)" } }

    // MARK: Sending

    var canSend: Bool { !submitting && !comments.isEmpty }
    /// "Send 1 comment".
    var sendTitle: String { comments.isEmpty ? "Send comments" : reviewSendTitle(comments: comments.count) }
    /// The working tree is on screen and matches HEAD.
    private var hasNothingToCommit: Bool { usesChanges && loaded && entries.isEmpty && list?.scope == .uncommitted }
    /// Commit asks for the working tree's files: never from an older host's PR diff.
    var canCommit: Bool { !submitting && !reviewsBase && missingBase == nil && !hasNothingToCommit && (usesChanges || (!entries.isEmpty && !filesArePR)) }

    /// Sends the comments as the agent's next turn; true once the host took it. The next review
    /// opens on what the agent does with them (Last turn).
    func sendComments(hosts: MobileHosts) async -> Bool {
        let text = usesChanges
            ? formatChangesReview(fileIDs: entries.map(\.id), comments: comments, scopeTitle: scopeTitle)
            : formatReview(fileIDs: entries.map(\.id), comments: comments, summary: "", reference: reference)
        return await send(text, hosts: hosts)
    }

    /// Asks the agent to commit what is under review, with the review's comments.
    func commit(hosts: MobileHosts) async -> Bool {
        let files = entries.map { diffs[$0.id] ?? DiffFile(listing: $0) }
        return await send(formatCommitRequest(files: files, comments: comments, summary: "", reference: usesChanges ? scopeTitle : reference),
                          hosts: hosts)
    }

    private func send(_ text: String, hosts: MobileHosts) async -> Bool {
        guard !submitting else { return false }
        guard let client = hosts.host(ref.host)?.connectedClient else {
            actionError = "The host is offline. Your comments are kept."
            return false
        }
        submitting = true
        defer { submitting = false }
        let agentID = ref.agent, sent = comments
        do {
            try await remoteReviewSend(text) { request in try await client.nativeThread(agentID: agentID, request: request) }
        } catch {
            actionError = reviewErrorText(error)
            return false
        }
        // Sent: the review closes, as the Mac's does; the next one starts over, on the agent's reply.
        loadedKey = nil
        // Words that didn't go stay: a comment written or changed meanwhile, and a half-written one, on screen or not.
        // A reload can have moved a comment's line, so it is known by when it was written.
        func went(_ comment: ReviewComment, saying text: String) -> Bool {
            sent.contains { $0.fileID == comment.fileID && $0.createdAt == comment.createdAt && $0.text == text }
        }
        comments = comments.filter { !went($0, saying: $0.text) }
        let written = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if written.isEmpty || selected.map({ went($0, saying: written) }) ?? true { clearSelection() }
        viewed = []
        collapsed = []
        revealed = [:]
        wholeFiles = []
        if usesChanges { pickedScope = .lastTurn }
        return true
    }

    private func query(_ query: RemoteAgentQuery) async throws -> RemoteAgentResult {
        guard let client = hosts?.host(ref.host)?.connectedClient else {
            throw RemoteHostClientError.rejected(code: "not_sent", message: "The host is offline.")
        }
        return try await request(client, ref.agent, query)
    }

    // MARK: Derived

    private func derive() {
        let (rows, totals) = reviewSummaries(listed: entries, comments: comments, viewed: viewed)
        if summaries != rows {
            summaries = rows
        }
        if self.totals != totals { self.totals = totals }
        let byFile = comments.reduce(into: [String: [Int: ReviewComment]]()) { $0[$1.fileID, default: [:]][$1.lineID] = $1 }
        if commentsByFile != byFile { commentsByFile = byFile }
        resolveFocus()
    }
}

/// A row of a file's unified diff, ready to draw: a hunk's header, a line, or a fold of
/// unchanged ones.
enum ReviewUnifiedRow: Identifiable, Equatable {
    case hunk(id: String, header: String)
    case line(SHDiffLineContent)
    case fold(id: String, span: ChangesFoldSpan)

    var id: String {
        switch self {
        case .hunk(let id, _), .fold(let id, _): id
        case .line(let line): line.id
        }
    }
}

/// A row of a file's diff side by side, ready to draw.
enum ReviewSplitDisplayRow: Identifiable, Equatable {
    case pair(id: String, old: SHDiffLineContent?, new: SHDiffLineContent?)
    case fold(id: String, span: ChangesFoldSpan)

    var id: String {
        switch self {
        case .pair(let id, _, _), .fold(let id, _): id
        }
    }
}

/// The colors a file's prepared text uses, read on the main actor.
struct ReviewTextPalette: Sendable {
    let keyword, type, string, number, function, comment: Color
    let addedWord, removedWord: Color

    @MainActor init(_ sh: SHPalette) {
        keyword = sh.synKeyword
        type = sh.synType
        string = sh.synString
        number = sh.synNumber
        function = sh.synFunction
        comment = sh.synComment
        // Changed words take the line's tint again, over the line's own: a stronger tint.
        addedWord = sh.doneTint
        removedWord = sh.failedTint
    }
}

/// A file's lines as drawn: syntax colors, and each changed word's stronger tint.
enum ReviewText {
    // ponytail: cancellation stops between lexer calls, not inside one long line's lexer.
    // Add lexer checkpoints only if measured single-line latency warrants the wider change.
    static func prepare(_ file: DiffFile, palette: ReviewTextPalette, words: Bool,
                        isCancelled: () -> Bool = { Task.isCancelled }) -> [Int: AttributedString] {
        guard !isCancelled() else { return [:] }
        let language = ReviewSyntax.language(forPath: file.displayPath)
        let changed = words ? DiffWords.changes(in: file, isCancelled: isCancelled) : [:]
        guard !isCancelled() else { return [:] }
        var lines: [Int: AttributedString] = [:]
        for line in file.hunks.lazy.flatMap(\.lines) {
            guard !isCancelled() else { return [:] }
            let ranges = changed[line.id] ?? []
            guard language != nil || !ranges.isEmpty else { continue }
            var text = language.map { colored(ReviewSyntax.spans(line.text, language: $0), palette, isCancelled: isCancelled) }
                ?? AttributedString(line.text)
            guard !isCancelled() else { return [:] }
            let tint = line.kind == .added ? palette.addedWord : palette.removedWord
            for range in DiffWords.stringRanges(ranges, in: line.text) {
                guard !isCancelled() else { return [:] }
                guard let lower = AttributedString.Index(range.lowerBound, within: text),
                      let upper = AttributedString.Index(range.upperBound, within: text) else { continue }
                text[lower..<upper].backgroundColor = tint
            }
            lines[line.id] = text
        }
        return isCancelled() ? [:] : lines
    }

    private static func colored(_ spans: [ReviewSyntax.Span], _ palette: ReviewTextPalette,
                                isCancelled: () -> Bool) -> AttributedString {
        var text = AttributedString()
        for span in spans {
            guard !isCancelled() else { return AttributedString() }
            var part = AttributedString(span.text)
            switch span.kind {
            case .keyword?: part.foregroundColor = palette.keyword
            case .type?: part.foregroundColor = palette.type
            case .string?: part.foregroundColor = palette.string
            case .number?: part.foregroundColor = palette.number
            case .function?: part.foregroundColor = palette.function
            case .comment?: part.foregroundColor = palette.comment
            case nil: break
            }
            text += part
        }
        return text
    }
}

extension ChangesFile {
    /// An older host's file as a list entry.
    init(listing file: DiffFile) {
        let status: ChangesFileStatus = file.isNew ? .added : file.isDeleted ? .deleted : file.isRenamed ? .renamed : .modified
        self.init(path: file.id, oldPath: file.isRenamed ? file.oldPath : nil, status: status, added: file.addedCount,
                  removed: file.removedCount, isBinary: file.isBinary)
    }
}

extension DiffFile {
    /// A listed file without its hunks, for the message that names the files.
    init(listing file: ChangesFile) {
        self.init(oldPath: file.oldPath ?? file.path, newPath: file.path, displayPath: file.path, isNew: file.status == .added,
                  isDeleted: file.status == .deleted, isRenamed: file.status == .renamed, isBinary: file.isBinary, hunks: [])
    }
}

extension SHDiffLineKind {
    init(_ kind: DiffLine.Kind) {
        switch kind {
        case .context: self = .context
        case .added: self = .added
        case .removed: self = .removed
        }
    }
}

extension SHFileStatus {
    init(_ status: ReviewFileStatus) {
        switch status {
        case .modified: self = .modified
        case .added: self = .added
        case .deleted: self = .deleted
        case .renamed: self = .renamed
        }
    }
}

extension SHReviewFileRow.Item {
    init(_ summary: ReviewFileSummary) {
        self.init(name: summary.name, directory: summary.directory, status: SHFileStatus(summary.status), added: summary.added,
                  removed: summary.removed, comments: summary.comments, viewed: summary.viewed)
    }
}

extension View {
    /// Counts this screen among the review's viewers while it is on screen, so a review shown
    /// anywhere keeps what it fetched (`ReviewStores.retainedReviews`), and follows the agent's
    /// turns, keeping its thread live over the thread's own screen.
    func reviewViewer(_ ref: AgentRef) -> some View {
        onAppear { ReviewStores.shared.appeared(ref) }
            .onDisappear { ReviewStores.shared.disappeared(ref) }
            .modifier(ReviewFollowsTurns(ref: ref))
            .keepsThreadLive(ref)
    }
}

/// Tells the review of each change to the agent's latest turn. The first snapshot is no change.
private struct ReviewFollowsTurns: ViewModifier {
    let ref: AgentRef
    @Environment(ThreadStores.self) private var threads

    private struct Latest: Equatable {
        let turn: ChangesTurn?
    }

    func body(content: Content) -> some View {
        content.onChange(of: threads.store(for: ref).snapshot.map { Latest(turn: $0.turnChanges?.last) }) { old, latest in
            guard let old, let latest else { return }
            ReviewStores.shared.store(for: ref).turnChanged(from: old.turn, to: latest.turn)
        }
    }
}

/// A host's refusal says what went wrong in its message; anything else describes itself.
