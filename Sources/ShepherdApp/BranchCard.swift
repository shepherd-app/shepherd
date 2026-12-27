import AppKit
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSessions
import ShepherdUI

// The thread's branch card (BranchCard, BranchCardMenu boards): where the agent works, read when
// the card opens (git's status and GitHub's pull request). Its menu runs the branch changes in
// `BranchGit` (Commit…, Push, Update from the base, Switch, New and Rename branch), each on the
// person's click; Change base only rewrites Shepherd's record.

/// What the card shows before anything is read: the space, the branch, and the space's other
/// branches.
struct BranchCardModel: Equatable {
    var space: String
    var branch: String
    /// A worktree Shepherd made: Change Base… applies.
    var worktree: Bool
    var directory: String?
    /// The checkout's changed files, new ones too, as its host counts them.
    var changedFiles: Int
    var others: [BranchCardOther] {
        didSet { asking = Self.asking(in: others) }
    }
    /// How many of the other branches' threads wait on the person, counted when `others` is set, not each time the card draws.
    private(set) var asking: Int

    init(space: String, branch: String, worktree: Bool, directory: String?, changedFiles: Int = 0, others: [BranchCardOther]) {
        self.space = space
        self.branch = branch
        self.worktree = worktree
        self.directory = directory
        self.changedFiles = changedFiles
        self.others = others
        asking = Self.asking(in: others)
    }

    private static func asking(in others: [BranchCardOther]) -> Int { others.reduce(0) { $0 + ($1.state == .attention ? 1 : 0) } }
}

/// Another thread's branch in the same space.
struct BranchCardOther: Equatable, Identifiable {
    var id: AgentID
    var branch: String
    var state: AgentState
    /// "asked you", "running", or how long since it last worked ("3d").
    var detail: String
}

struct BranchCardStatus: Equatable, Sendable {
    var git: BranchCardGit
    var pull: PullRequestSummary?
    /// The base the space or worktree names, when no such branch is here.
    var missingBase: String?
    /// A rebase or merge stopped here, waiting on the person.
    var conflict: BranchGit.Conflict?
    /// "2m ago", when it last fetched, made as the card reads so it moves on with each read.
    var fetched: String?
}

enum BranchCardAction: Equatable {
    case showChanges, commit, copyBranch, showInFinder
    case push, update, newBranch, renameBranch
    /// The branch's own upstream: fast-forward to it, choose rebase or merge, or fix one that is gone.
    case pull, sync, publishAgain
    case track(String)
    case fetch
    /// The card swaps itself for the Branch picker (the view handles these).
    case pickBranch, pickBase, pickFix, pickUpstream
    case switchBranch(String)
    /// Re-point the thread at another checkout that has the branch (branch, path); no git runs.
    case moveToCheckout(String, String)
    case changeBase(String)
    case openPull(ForgeItemRef)
    case select(AgentID)

    /// Writes to the branch from its upstream, to origin's gone copy, or to what it tracks.
    var syncsUpstream: Bool {
        switch self {
        case .pull, .sync, .publishAgain, .track: true
        default: false
        }
    }
}

/// The header's way into the card for one agent; equal by agent, so the toolbar's equality holds.
struct BranchCardHandle: Equatable {
    let agentID: AgentID
    let card: @MainActor () -> BranchCardModel?
    let load: @MainActor (BranchCardModel) async -> BranchCardStatus
    let perform: @MainActor (BranchCardAction) -> Void
    /// The checkout's branches for the Switch branch and Change base pickers.
    var branches: @MainActor () async throws -> BranchPickerList = { throw BranchGit.Failure(message: "This thread has no checkout.") }

    /// The sync row offers its action (`ShepherdViewModel.branchSyncWrites`); without, it only reads.
    var syncs = false

    static func == (a: Self, b: Self) -> Bool { a.agentID == b.agentID }
}

extension BranchCardModel {
    /// Every other thread in the space on a branch of its own (`AgentBranchPeer.peers`).
    static func others(of agent: Agent, in agents: [Agent], now: Date = Date()) -> [BranchCardOther] {
        AgentBranchPeer.peers(of: agent, in: agents, now: now).map {
            BranchCardOther(id: $0.id, branch: $0.branch, state: AgentState($0.status), detail: $0.detail)
        }
    }
}

/// One thread's branch card: what it last read, read again when the card shows, when the branch
/// moves, when the view model asks (its checkout's count moved while the thread was on screen),
/// when a turn ends, and every `interval` while it is on screen.
@MainActor
@Observable
final class BranchCardStore {
    static let interval: Duration = .seconds(30)

    private(set) var card: BranchCardModel?
    private(set) var status: BranchCardStatus?
    /// Bumped to read again now (a turn ended).
    private(set) var refreshRequest = 0
    /// The commits a push the card started sends, while it runs: the card shows "Pushing 1 commit" until it lands.
    var pushing: Int?
    /// A pull the card started is running.
    var pulling = false
    /// The base git last named, and the checkout it was read in: whether the next read starts by asking GitHub.
    @ObservationIgnored var lastBase: (directory: String, base: String?)?
    @ObservationIgnored let handle: BranchCardHandle

    init(handle: BranchCardHandle) { self.handle = handle }

    func requestRefresh() { refreshRequest &+= 1 }

    func refresh() async {
        let next = handle.card()
        if next != card { card = next }
        guard let next else { return }
        let read = await handle.load(next)
        if read != status { status = read }
    }
}

@MainActor
extension ShepherdViewModel {
    func branchCardStore(for id: AgentID) -> BranchCardStore {
        if let store = branchCardStores[id] { return store }
        let store = BranchCardStore(handle: branchCardHandle(for: id))
        branchCardStores[id] = store
        return store
    }

    /// The branch card's reads and actions for one of this Mac's agents.
    func branchCardHandle(for id: AgentID) -> BranchCardHandle {
        return BranchCardHandle(agentID: id, card: { [weak self] in self?.branchCard(id) }, load: { [weak self] card in
            await self?.loadBranchCard(id, card) ?? BranchCardStatus(git: BranchCardGit())
        }, perform: { [weak self] action in self?.performBranchCard(action, on: id) }, branches: { [weak self] in
            guard let self, let directory = self.checkoutDirectory(of: id) else { throw BranchGit.Failure(message: "This thread has no checkout.") }
            return try await self.branchPickerList(cwd: directory, agent: id)
        }, syncs: branchSyncWrites)
    }

    /// A checkout's branches for a picker, read by This Mac's host (a thread's checkout, else its
    /// space's): `ChangesBranches` with each worktree's thread named, and whether `agent` could
    /// move to another checkout now.
    func branchPickerList(cwd: String, agent id: AgentID? = nil, space: SpaceID? = nil) async throws -> BranchPickerList {
        let directory = (cwd as NSString).expandingTildeInPath
        let read = try await hostBranches(agent: id, space: space)
        let agent = id.flatMap { cardAgent($0)?.agent }
        let threads = Dictionary(state.agents.compactMap { agent in agent.worktreePath.map { (Self.standard($0), agent.name) } },
                                 uniquingKeysWith: { first, _ in first })
        // git names worktrees by their real path (/private/var, not /var).
        let main = await Task.detached { (try? GitWorktree.primaryCheckout(at: directory)).map { Self.standard(PiSessionFolder.realPath($0)) } }.value
        return BranchPickerList(branches: read, threads: threads, mainCheckout: main, busy: agent.flatMap(Self.moveBlocker))
    }

    /// Why a thread can't move to another checkout now, in the picker's words; nil when it can.
    nonisolated static func moveBlocker(_ agent: Agent) -> String? {
        if agent.status == .blocked || agent.waitingOn != nil { return "it asks you" }
        return agent.status == .working ? "running" : nil
    }

    /// A thread's checkout's branches (`changesBranches`), or a space's (`creationBranches`), as This Mac's host reads them.
    func hostBranches(agent: AgentID? = nil, space: SpaceID? = nil) async throws -> ChangesBranches {
        guard let host = localHost else { throw BackgroundHostClient.HostStarting() }
        if let agent {
            guard case .changesBranches(let branches) = try await remoteHosts.agentQuery(RemoteAgentRef(hostID: host.id, agentID: agent),
                                                                                          query: .changesBranches()) else {
                throw ChangesError(ChangesError.unavailable, "Couldn’t read the branches.")
            }
            return branches
        }
        guard let space else { throw ChangesError(ChangesError.invalid, "No checkout to read.") }
        return try await remoteHosts.creationBranches(hostID: host.id, spaceID: space)
    }

    /// The card of a thread running on another Mac (GXRemote): its branch and that host's other threads on theirs. This Mac can't read
    /// that checkout's git, so it has no numbers and no actions beyond Show Changes and Copy Branch Name.
    func remoteBranchCardStore(for ref: RemoteAgentRef) -> BranchCardStore {
        if let store = remoteBranchCardStores[ref] { return store }
        let store = BranchCardStore(handle: BranchCardHandle(agentID: ref.agentID, card: { [weak self] in self?.remoteBranchCard(ref) },
                                                             load: { _ in BranchCardStatus(git: BranchCardGit()) },
                                                             perform: { [weak self] action in self?.performRemoteBranchCard(action, on: ref) }))
        remoteBranchCardStores[ref] = store
        return store
    }

    private func remoteBranchCard(_ ref: RemoteAgentRef) -> BranchCardModel? {
        guard let connection = remoteHosts.allConnections.first(where: { $0.id == ref.hostID }),
              let agent = connection.state.agents.first(where: { $0.id == ref.agentID }), let label = AgentBranchLabel(agent: agent) else { return nil }
        return BranchCardModel(space: connection.state.spaces.first { $0.id == agent.spaceID }?.name ?? "", branch: label.branch, worktree: false,
                               directory: nil, others: BranchCardModel.others(of: agent, in: connection.state.agents))
    }

    private func performRemoteBranchCard(_ action: BranchCardAction, on ref: RemoteAgentRef) {
        switch action {
        case .showChanges: openRemoteReview(ref, path: nil)
        case .copyBranch:
            guard let branch = remoteBranchCard(ref)?.branch else { return }
            ShepherdViewModel.copyToPasteboard(branch)
        case .select(let other): selectSidebarRow(.remote(RemoteAgentRef(hostID: ref.hostID, agentID: other)))
        default: break
        }
    }

    /// The agent the card is for, and the workspace it is listed in.
    func cardAgent(_ id: AgentID) -> (agent: Agent, state: ShepherdState)? {
        state.agents.first(where: { $0.id == id }).map { ($0, state) }
    }

    /// Record a worktree thread's branch or base where it runs: This Mac's host.
    func recordWorktree(_ id: AgentID, branch: String? = nil, base: String? = nil) async throws {
        guard let ref = localRef(id) else { throw BackgroundHostClient.HostStarting() }
        _ = try await remoteHosts.agentQuery(ref, query: .setWorktree(branch: branch, base: base))
    }

    nonisolated static func standard(_ path: String) -> String {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardized.path
    }

    private func branchCard(_ id: AgentID) -> BranchCardModel? {
        guard let (agent, state) = cardAgent(id), let label = AgentBranchLabel(agent: agent) else { return nil }
        return BranchCardModel(space: state.spaces.first { $0.id == agent.spaceID }?.name ?? "", branch: label.branch,
                               worktree: agent.worktreeBranch != nil, directory: checkoutDirectory(of: id), changedFiles: label.changedFiles,
                               others: BranchCardModel.others(of: agent, in: state.agents))
    }

    private func loadBranchCard(_ id: AgentID, _ card: BranchCardModel) async -> BranchCardStatus {
        guard let directory = card.directory else { return BranchCardStatus(git: BranchCardGit()) }
        let base = cardAgent(id).flatMap { $0.agent.changesBase(in: $0.state) }
        let store = branchCardStores[id]
        let last = store?.lastBase
        let expected = base.map(BranchCardGitReader.baseName) ?? (last?.directory == directory ? last?.base : nil)
        let forge = branchForge
        // Tasks, not `async let`, which this function would wait for even when it doesn't use the answer.
        let ask = { Task { await forge.pullRequest(directory: (directory as NSString).expandingTildeInPath, branch: card.branch) } }
        // The base branch itself has no pull request of its own; any other branch's is read beside git.
        let asked = expected == card.branch ? nil : ask()
        let (read, conflict) = await Task.detached { (BranchCardGitReader.read(cwd: directory, base: base), BranchGit.conflict(cwd: directory)) }.value
        store?.lastBase = (directory, read.base)
        var status = BranchCardStatus(git: read, conflict: conflict, fetched: read.fetchedAt.map { ForgePresentation.ago($0) })
        if let base, read.base == nil, let branch = read.sync?.branch, branch != BranchCardGitReader.baseName(base) { status.missingBase = base }
        guard let resolved = read.base, resolved != card.branch, read.sync?.branch == card.branch else { return status }
        status.pull = await (asked ?? ask()).value
        return status
    }

    func performBranchCard(_ action: BranchCardAction, on id: AgentID) {
        // Held here as well as in the card: no route to these writes but this one.
        guard branchSyncWrites || !action.syncsUpstream else { return }
        switch action {
        case .showChanges:
            openReview(agentID: id, path: nil)
        case .commit: branchSheet = .commit(id)
        case .copyBranch:
            guard let branch = branchCard(id)?.branch else { return }
            ShepherdViewModel.copyToPasteboard(branch)
        case .showInFinder:
            guard let directory = checkoutDirectory(of: id) else { return }
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: (directory as NSString).expandingTildeInPath)])
        // The thread's own pull request opens beside it, in the side pane's Pull request tab.
        case .openPull(let ref): showBranchPullRequest(ref, for: id)
        case .select(let other):
            selectAgent(other)
        case .pickBranch, .pickBase, .pickFix, .pickUpstream: break
        case .pull: pullBranch(id)
        case .sync: branchSheet = .sync(id)
        case .publishAgain: branchSheet = .publishAgain(id)
        case .track(let upstream):
            guard let cwd = checkoutDirectory(of: id), let expected = branchCardStores[id]?.status?.git.sync else { return }
            branchGit(id, "Couldn’t track \(upstream)") { try BranchGit.track(cwd: cwd, expected: expected, upstream: upstream) }
        case .fetch: fetchOrigin(id)
        case .update: branchSheet = .update(id)
        case .newBranch: branchSheet = .newBranch(id)
        case .renameBranch: branchSheet = .renameBranch(id)
        case .push:
            guard let card = branchCard(id), let cwd = card.directory else { return }
            let store = branchCardStores[id]
            guard let expected = store?.status?.git.sync, expected.branch == card.branch, expected.canPush else { return }
            store?.pushing = max(1, expected.ahead ?? 0)
            branchGit(id, "Couldn’t push \(card.branch)", finished: { store?.pushing = nil }) { try BranchGit.push(cwd: cwd, branch: card.branch, expected: expected) }
        case .switchBranch(let name):
            guard let cwd = checkoutDirectory(of: id) else { return }
            branchGit(id, "Couldn’t switch to \(name)", rewritesTree: true, record: { local in (local, nil) }) { try BranchGit.switchBranch(cwd: cwd, to: name) }
        case .moveToCheckout(let branch, let path):
            Task {
                do {
                    try await moveThreadToCheckout(id, path: path, branch: branch)
                } catch {
                    actionError = ActionError(title: "Couldn’t move to \(branch)", message: ActionError.describe(error))
                }
                branchCardStores[id]?.requestRefresh()
            }
        case .changeBase(let base):
            Task {
                do {
                    try await recordWorktree(id, base: base)
                    branchCardStores[id]?.requestRefresh()
                    reloadChanges(of: id)
                }
                catch { actionError = ActionError(title: "Couldn’t change the base", message: ActionError.describe(error)) }
            }
        }
    }

    /// Pull: fast-forwards to the branch's own upstream. One that can't (uncommitted files, commits on both sides) opens
    /// the sync sheet, which says why and offers what there is to do.
    private func pullBranch(_ id: AgentID) {
        guard let cwd = checkoutDirectory(of: id), let store = branchCardStores[id], let expected = store.status?.git.sync, !store.pulling else { return }
        store.pulling = true
        Task {
            let end = await personWriteBegan(id)
            defer { end?() }
            do { _ = try await Task.detached(priority: .userInitiated) { try BranchGit.sync(cwd: cwd, expected: expected, method: .pull) }.value }
            catch { branchSheet = .sync(id, problem: ActionError.describe(error)) }
            store.pulling = false
            readCheckoutOnHost(id)
            store.requestRefresh()
            reloadChanges(of: id)
        }
    }

    /// Fetch from origin, for a base or an upstream that isn't here yet.
    func fetchOrigin(_ id: AgentID) {
        guard let cwd = checkoutDirectory(of: id) else { return }
        branchGit(id, "Couldn’t fetch from origin", finished: { [weak self] in self?.reloadChanges(of: id) }) { try BranchGit.fetchAll(cwd: cwd) }
    }

    /// Records the base for the checkout `id` works in, where it came from: a worktree's own, else the space's (Settings ▸ Spaces).
    func chooseBase(_ base: String, for id: AgentID) {
        guard let agent = cardAgent(id)?.agent else { return }
        if agent.worktreeBase != nil { performBranchCard(.changeBase(base), on: id) } else { setWorktreeBase(base, for: agent.spaceID) }
    }

    /// The thread is on its space's base branch, which has no pull request of its own (a release out of it is not this thread's).
    func isOnBaseBranch(_ id: AgentID) -> Bool {
        guard let (agent, state) = cardAgent(id), let branch = AgentBranchLabel(agent: agent)?.branch,
              let base = agent.changesBase(in: state) ?? branchCardStores[id]?.status?.git.base else { return false }
        return BranchCardGitReader.baseName(base) == branch
    }

    /// One `BranchGit` change off the main thread: its failure in words, then the checkout read
    /// again and, for a worktree, the branch Shepherd records for it (`record` → branch, base).
    /// `rewritesTree`: it changes the working tree under a turn running there, which the host is told.
    /// `finished` runs once it ends, either way, before the card reads again.
    func branchGit<T: Sendable>(_ id: AgentID, _ failure: String, rewritesTree: Bool = false, record: ((T) -> (String?, String?))? = nil,
                                finished: (@MainActor () -> Void)? = nil, _ work: @escaping @Sendable () throws -> T) {
        Task {
            var end: (@MainActor () -> Void)?
            if rewritesTree { end = await personWriteBegan(id) }
            defer { end?() }
            do {
                let value = try await Task.detached(priority: .userInitiated, operation: work).value
                if let record, cardAgent(id)?.agent.worktreeBranch != nil {
                    let (branch, base) = record(value)
                    try await recordWorktree(id, branch: branch, base: base)
                }
            } catch {
                actionError = ActionError(title: failure, message: ActionError.describe(error))
            }
            finished?()
            readCheckoutOnHost(id)
            branchCardStores[id]?.requestRefresh()
        }
    }
}

/// A sheet the branch card opens over the window.
enum BranchSheet: Identifiable, Equatable {
    case commit(AgentID), update(AgentID), newBranch(AgentID), renameBranch(AgentID), publishAgain(AgentID)
    /// `problem`: why the pull that opened it stopped.
    case sync(AgentID, problem: String? = nil)

    var id: String {
        switch self {
        case .commit(let id): "commit-\(id.rawValue)"
        case .sync(let id, _): "sync-\(id.rawValue)"
        case .publishAgain(let id): "publish-\(id.rawValue)"
        case .update(let id): "update-\(id.rawValue)"
        case .newBranch(let id): "new-\(id.rawValue)"
        case .renameBranch(let id): "rename-\(id.rawValue)"
        }
    }
}
