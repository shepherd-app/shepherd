import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// gh couldn't say whether there is a pull request (offline, signed out, rate limited, missing or too slow).
struct PullRequestLookupFailure: Error {
    var status: Int32
    var said: String
    /// gh answered with a pull request on another host, which `ForgeItemRef` can't name.
    var elsewhere: ForeignPullRequest?
}

/// A pull request away from github.com (GitHub Enterprise): the address and head branch, which are all a run records.
struct ForeignPullRequest: Equatable {
    var url: String
    var host: String
    var headRefName: String

    /// gh's `--json` answer. Nil unless its address is `https://host/owner/name/pull/N` off github.com.
    init?(json: Data) {
        struct Read: Decodable { var url: String; var headRefName: String }
        guard let read = try? JSONDecoder().decode(Read.self, from: json),
              let parts = URLComponents(string: read.url), parts.scheme == "https", parts.user == nil,
              parts.password == nil, parts.query == nil, parts.fragment == nil,
              let host = parts.host?.lowercased(), !["github.com", "www.github.com"].contains(host),
              host.first?.isLetter == true || host.first?.isNumber == true,
              host.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".-".contains($0)) }) else { return nil }
        let path = parts.path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard path.count == 5, path[0].isEmpty, ForgeItemRef.isValidRepo(path[1] + "/" + path[2]), path[3] == "pull",
              let number = Int(path[4]), number > 0 else { return nil }
        self.url = read.url
        self.host = host
        self.headRefName = read.headRefName
    }

    /// The hosts in `git remote -v`'s listing.
    static func remoteHosts(_ listing: String) -> Set<String> {
        Set(listing.split(separator: "\n").compactMap { line in
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count > 1, let key = CanonicalRepoKey(remote: String(fields[1])) else { return nil }
            return key.value.split(separator: "/").first.map(String.init)
        })
    }

    /// The host of one of `cwd`'s remotes, or one gh is signed in to (a remote written with an SSH alias names neither).
    static func isKnownHost(_ host: String, cwd: String) async -> Bool {
        await Task.detached {
            if let remotes = try? BoundedCommand.run(["/usr/bin/git", "-C", cwd, "remote", "-v"], timeout: 10), remotes.status == 0,
               remoteHosts(String(decoding: remotes.output, as: UTF8.self)).contains(host) { return true }
            // The host is an argument of the script, never part of it.
            let script = "gh auth status --hostname \"$1\""
            return (try? BoundedCommand.run(["/bin/zsh", "-l", "-c", script, "zsh", host], timeout: 20))?.status == 0
        }.value
    }
}

extension ThreadPullRequest {
    /// `gh pr view` in `cwd` through a login shell: the lookup a host with no app uses. Nil when the
    /// branch has no pull request; throws when gh couldn't say.
    public static func lookup(cwd: String, includeChecks: Bool = false) async throws -> ThreadPullRequest? {
        let fields = Self.fields + (includeChecks ? ",statusCheckRollup,mergeable" : "")
        return try await Task.detached {
            let result = try BoundedCommand.run(["/bin/zsh", "-l", "-c", "GH_PROMPT_DISABLED=1 gh pr view --json \(fields)"],
                                                directory: URL(fileURLWithPath: cwd, isDirectory: true), timeout: 20)
            return try answer(status: result.status, output: result.output, errors: result.errors)
        }.value
    }

    /// The pull request at `url`, asked from `cwd`: for one no checkout's branch leads to any more.
    public static func lookup(url: String, cwd: String) async throws -> ThreadPullRequest? {
        try await Task.detached {
            // The URL is an argument of the script, never part of it.
            let script = "GH_PROMPT_DISABLED=1 gh pr view \"$1\" --json \(fields)"
            let result = try BoundedCommand.run(["/bin/zsh", "-l", "-c", script, "zsh", url],
                                                directory: URL(fileURLWithPath: cwd, isDirectory: true), timeout: 20)
            return try answer(status: result.status, output: result.output, errors: result.errors)
        }.value
    }

    /// gh exits 1 both for "no pull request" and for not reaching GitHub, so only its words tell them apart.
    static func answer(status: Int32, output: Data, errors: Data) throws -> ThreadPullRequest? {
        if status == 0, let link = ThreadPullRequest(json: String(decoding: output, as: UTF8.self)) { return link }
        let said = String(decoding: errors, as: UTF8.self)
        if status != 0, said.contains("no pull requests found") { return nil }
        throw PullRequestLookupFailure(status: status, said: said, elsewhere: status == 0 ? ForeignPullRequest(json: output) : nil)
    }
}

/// What whoever hosts pull request links decides: the switch as a value, the lookup, the
/// worktree delete, and what the user is told. The app passes its own (busy-checkout checks, its
/// banners); a host with no app takes `SessionServer.headlessPullRequestHosting`.
public struct PullRequestLinkHosting {
    /// Settings ▸ Worktrees ▸ Close threads when their pull request merges (`HostSettings.closeOnMerge`).
    public var closeOnMerge: @MainActor () -> Bool
    /// The branch's pull request in a checkout; nil for none. Throws when gh couldn't say.
    public var lookup: @MainActor (_ cwd: String) async throws -> ThreadPullRequest?
    /// The pull request at a URL (a loop's, whose Build thread is gone). Throws when gh couldn't say.
    public var lookupURL: @MainActor (_ url: String, _ cwd: String) async throws -> ThreadPullRequest? = {
        try await ThreadPullRequest.lookup(url: $0, cwd: $1)
    }
    /// Read-only observation for Fleet workers without a local checkout.
    var workerRead: ForgeService.Runner?
    /// Whether a host that isn't github.com is one this checkout or gh knows.
    var knowsHost: @MainActor (_ host: String, _ cwd: String) async -> Bool = {
        await ForeignPullRequest.isKnownHost($0, cwd: $1)
    }
    /// Deletes a worktree thread with its checkout and local branch, or throws having kept them.
    /// Returns a local branch it had to keep (`GitWorktree.remove`).
    public var removeWorktreeAgent: @MainActor (AgentID) async throws -> String?
    /// Links or notes changed.
    public var changed: @MainActor () -> Void = {}
    /// A merged thread was closed; `remote` says what became of its branch on GitHub,
    /// `keptBranch` names a local branch that stayed.
    public var closed: @MainActor (_ agent: Agent, _ link: ThreadPullRequest, _ branch: String, _ remote: String,
                                   _ keptBranch: String?) -> Void = { _, _, _, _, _ in }
    /// A merged thread was kept, for `reason` (said once per reason).
    public var keptOpen: @MainActor (_ agent: Agent, _ link: ThreadPullRequest, _ reason: String) -> Void = { _, _, _ in }

    public init(closeOnMerge: @escaping @MainActor () -> Bool,
                lookup: @escaping @MainActor (String) async throws -> ThreadPullRequest?,
                removeWorktreeAgent: @escaping @MainActor (AgentID) async throws -> String?) {
        self.closeOnMerge = closeOnMerge
        self.lookup = lookup
        self.removeWorktreeAgent = removeWorktreeAgent
    }
}

extension SessionServer {
    /// Hosting with no app: gh through a login shell and a checked automatic close. What the
    /// user is told is only logged unless the host replaces `closed` and `keptOpen`.
    @MainActor
    public func headlessPullRequestHosting(closeOnMerge: @escaping @MainActor () -> Bool) -> PullRequestLinkHosting {
        var hosting = PullRequestLinkHosting(
            closeOnMerge: closeOnMerge,
            lookup: { [unowned self] cwd in
                let agents = self.state.agents
                let worker = agents.first { $0.worktreePath == cwd && $0.startedBy != nil }
                let lead = worker?.startedBy?.agentID
                let includeChecks = lead.map { id in agents.contains { $0.id == id && $0.orchestrator != nil } } ?? false
                return try await ThreadPullRequest.lookup(cwd: cwd, includeChecks: includeChecks)
            },
            removeWorktreeAgent: { [unowned self] id in
                guard let observer = self.pullRequestLinks else { throw OrchestratorRefusal("No active merge observer.") }
                return try await observer.removeVerified(id)
            })
        hosting.workerRead = ForgeService.gh
        hosting.closed = { agent, link, _, _, kept in
            ShepherdLog.info("closed \(agent.id): pull request #\(link.ref.number) merged\(kept.map { "; kept branch \($0)" } ?? "")")
        }
        hosting.keptOpen = { agent, link, reason in ShepherdLog.info("kept \(agent.id) after #\(link.ref.number) merged: \(reason)") }
        return hosting
    }

    /// Delete Worktree's rule: no other thread's tab, and no thread starting, is in the checkout.
    @MainActor
    func verifyWorktreeUnused(_ path: String, except id: AgentID) throws {
        let queries = storageQueries ?? WorktreeQueries(server: self)
        // Match WorktreeQueries' Foundation spelling (notably /var vs /private/var).
        try queries.verifyCheckoutUnused(URL(fileURLWithPath: path).resolvingSymlinksInPath().standardized.path, except: id)
        let root = PiHome.canonical(path)
        // A fork may carry its checkout independently of its pane cwd. An app
        // tab can also have a newer layout than the server tab with the same ID.
        func inside(_ cwd: String) -> Bool {
            let canonical = PiHome.canonical((cwd as NSString).expandingTildeInPath)
            return canonical == root || canonical.hasPrefix(root + "/")
        }
        let current = state
        let own = current.agents.first { $0.id == id }
        guard !queries.starting.values.contains(where: inside),
              !current.agents.contains(where: { $0.id != id && $0.worktreePath.map(inside) == true }),
              !(current.tabs + (queries.hosting?.tabs() ?? [])).contains(where: { tab in
                  tab.layout.leaves.contains { leaf in
                      !(tab.id == own?.tabID && leaf.id == own?.paneID) && inside(leaf.cwd)
                  }
              }) else { throw RemoteCreateAgentError("Another thread uses this checkout.") }
    }

    /// The pull request a run's thread opened, recorded on its settled runs that have none as the link is found.
    @MainActor
    func runPullRequestSeen(_ agentID: AgentID, url: String, head: String) {
        guard isRunBranch(agentID, head) else { return }
        queue.async { [self] in
            runLog.setPullRequest(agentID: agentID, url: url, onlySettledWithout: true)
        }
    }

    /// Whether `branch` is the worktree branch of a thread an automation started.
    @MainActor
    func isRunBranch(_ agentID: AgentID, _ branch: String) -> Bool {
        guard let agent = state.agents.first(where: { $0.id == agentID }), agent.automationOrigin != nil else { return false }
        return agent.worktreeBranch == branch
    }

    /// Keeps each thread's pull request link from here on, closing merged ones per the switch,
    /// looked up again as a turn ends; this Mac's app is pushed the links and notes. Once per server.
    @MainActor
    @discardableResult
    public func servePullRequestLinks(_ hosting: PullRequestLinkHosting) -> PullRequestLinks {
        var hosting = hosting
        let changed = hosting.changed
        hosting.changed = { [weak self] in
            changed()
            guard let self, let links = self.pullRequestLinks else { return }
            let push = RemoteReply.pullRequestLinks(links: links.links, notes: links.closeNotes)
            self.queue.async {
                self.pullRequestLinksPush = push
                self.sendToLocalApps(push)
            }
        }
        let links = PullRequestLinks(server: self, hosting: hosting)
        pullRequestLinks = links
        let onStatus = onAgentStatus
        onAgentStatus = { id, status, failure in
            onStatus?(id, status, failure)
            MainActor.assumeIsolated { links.statusChanged(id, status) }
        }
        return links
    }
}

/// Adaptive cadence for active Orchestrator pull-request observation. Ordinary threads stay on
/// `PullRequestLinks.pollInterval` (180s), while active Orchestrator work waiting on CI checks,
/// mergeability computation, PR discovery, or observed merge landing polls quickly and backs off
/// smoothly when nothing changes or lookups fail.
struct PullRequestObservationSchedule: Sendable, Equatable {
    static let activeInterval: TimeInterval = 15
    static let warmInterval: TimeInterval = 30
    static let steadyInterval: TimeInterval = 60
    static let idleInterval: TimeInterval = 180

    private(set) var unchangedPolls: Int = 0
    private(set) var consecutiveFailures: Int = 0

    mutating func recordObservation(changed: Bool, failed: Bool) {
        if changed {
            unchangedPolls = 0
            consecutiveFailures = 0
        } else if failed {
            consecutiveFailures += 1
        } else {
            consecutiveFailures = 0
            unchangedPolls += 1
        }
    }

    mutating func nudge() {
        unchangedPolls = 0
        consecutiveFailures = 0
    }

    func nextInterval(hasUrgentWork: Bool) -> TimeInterval {
        guard hasUrgentWork else { return Self.idleInterval }
        let base: TimeInterval
        if unchangedPolls < 4 {
            base = Self.activeInterval
        } else if unchangedPolls < 8 {
            base = Self.warmInterval
        } else {
            base = Self.steadyInterval
        }
        guard consecutiveFailures > 0 else { return base }
        let factor = pow(2.0, Double(min(consecutiveFailures, 4)))
        return min(Self.idleInterval, base * factor)
    }
}

/// Close threads when their pull request merges: the link each local thread keeps to its branch's
/// pull request, looked up at turn end, as the side pane opens and on a poll, and the close it
/// drives once a merge is seen. Not persisted.
@MainActor
public final class PullRequestLinks {
    /// How often open pull requests are looked up again: merges usually land while a thread idles.
    public static let pollInterval: Duration = .seconds(180)
    nonisolated static let pollIntervalSeconds: TimeInterval = 180
    /// Failures past the first the poll retries a thread without an open link, on every automatic
    /// path alike; an authoritative answer starts the count over, and an explicit refresh always asks.
    static let lookupRetries = 3

    /// Each thread's link, as last looked up.
    public private(set) var links: [AgentID: ThreadPullRequest] = [:]
    /// Why a merged pull request's thread was kept open (running, uncommitted changes…).
    public private(set) var closeNotes: [AgentID: String] = [:]
    /// The pull request each thread was last seen with open in this host's run: only a merge seen
    /// happening closes a thread, never one found merged after a restart.
    private var seenOpen: [AgentID: ForgeItemRef] = [:]
    /// Threads the poll has looked up at least once in this host's run.
    private var polled: Set<AgentID> = []
    /// Consecutive lookup failures (offline, rate-limited, gh missing…) per thread without an
    /// open link: past `lookupRetries` the poll rests until an answer or an explicit refresh recovers.
    /// An authoritative answer — a pull request or none — always resets the count.
    private var lookupFailures: [AgentID: Int] = [:]
    /// A failed lookup may hide a replacement PR. Keep the old link closed until GitHub answers.
    private var staleClosures: Set<AgentID> = []
    /// Threads whose turn runs: the one that ends looks its link up again.
    private var working: Set<AgentID> = []
    private var closing: Set<AgentID> = []
    private var lookups: Set<AgentID> = []
    /// While a poll runs, the latest answer for each folder looked up: threads sharing one ask gh once a pass.
    /// Each entry carries the branch it was asked on, so a thread that left it reuses no stale answer.
    private var passAnswers: [String: (asked: Int, link: ThreadPullRequest?, branch: String?)]?
    private var asked = 0
    /// A caller while one is under way gets that one's answer, not the link from before it.
    private var refreshes: [AgentID: Task<ThreadPullRequest?, Never>] = [:]
    var observationSchedule = PullRequestObservationSchedule()
    private var pollWait: (id: UUID, continuation: CheckedContinuation<Void, Never>)?
    private var pendingNudge = false
    /// Test seam for deterministic poll-loop lifecycle tests without wall-clock sleeps.
    var pollSleep: (@MainActor (TimeInterval) async -> Void)?
    /// Test seam for overriding full-poll cadence in lifecycle tests.
    var fullPollIntervalOverride: TimeInterval?
    /// Test seam for injecting a synthetic clock in lifecycle tests.
    var now: @MainActor () -> Date = { Date() }
    /// Test seam for pure unit tests without a live SessionServer.
    var workspaceOverride: (@MainActor () -> ShepherdState)?
    /// Test seam for observing remote-only poll outcomes in pure unit tests.
    var remotePullRefresher: (@MainActor (AgentID, Int) async -> (changed: Bool, failed: Bool))?
    private weak var server: SessionServer?
    private let hosting: PullRequestLinkHosting
    var workerRead: ForgeService.Runner? { hosting.workerRead }
    private var workspace: ShepherdState? { workspaceOverride?() ?? server?.state }

    init(server: SessionServer?, hosting: PullRequestLinkHosting) {
        self.server = server
        self.hosting = hosting
    }

    /// Unlike refresh, admission must not reuse a cached answer when gh fails.
    /// gh pr view accepts an assigned branch as a selector too. Never take
    /// URLs, branch names, or repository arguments from worker prose.
    func workerReview(branch: String, cwd: String) async -> ThreadPullRequest? {
        guard branch.hasPrefix("fleet/"), ChangesService.isSafeName(branch) else { return nil }
        return try? await hosting.lookupURL(branch, cwd)
    }

    func reviewLookup(_ ref: ForgeItemRef, cwd: String) async -> ThreadPullRequest? {
        try? await hosting.lookupURL(ref.url, cwd)
    }

    /// A turn that ended may have opened, pushed to or merged the branch's pull request.
    func statusChanged(_ id: AgentID, _ status: AgentStatus) {
        if status == .working {
            working.insert(id)
        } else if working.remove(id) != nil, status == .done || status == .idle {
            let deskOwnsCompletion = server?.orchestratorDesk != nil && workspace?.agents.contains {
                guard let work = $0.orchestrator?.work(of: id) else { return false }
                return work.reviews == nil
            } == true
            if !deskOwnsCompletion { Task { await automaticRefresh(id) } }
        }
    }

    /// Looks the thread's pull request up again and records the link; a merge seen happening may
    /// close the thread. Returns the link (nil: none); when gh couldn't say, the one already known.
    @discardableResult
    public func refresh(_ id: AgentID) async -> ThreadPullRequest? {
        await freshPull(id) ?? links[id]
    }

    /// The automatic paths' refresh — the poll, a turn's end, the lead's rest — skipped past the
    /// failure budget, returning what is already known. An open link never rests, and an answer the
    /// pass already read for the checkout costs nothing, so neither is gated. Explicit callers (the
    /// side pane, a review check) use `refresh`, which always asks.
    @discardableResult
    public func automaticRefresh(_ id: AgentID) async -> ThreadPullRequest? {
        await automaticRefresh(id, usingPassAnswer: false) ?? links[id]
    }

    private func automaticRefresh(_ id: AgentID, usingPassAnswer: Bool) async -> ThreadPullRequest? {
        if usingPassAnswer, let state = workspace, let agent = state.agents.first(where: { $0.id == id }),
           passAnswers?[Self.cwd(of: agent, in: state)] != nil {
            return await refresh(id, usingPassAnswer: true)
        }
        if links[id]?.isOpen != true, lookupFailures[id, default: 0] > Self.lookupRetries {
            // Resting is not absence: a Build thread still waiting on its pull request keeps its
            // grace and its place in the poll, asking nothing until an answer or explicit refresh.
            if await server?.loopBuildLookupFailed(id) == true { polled.remove(id) }
            return nil
        }
        return await refresh(id, usingPassAnswer: usingPassAnswer)
    }

    /// An explicit decision must never bind to the cached head after a lookup failure.
    func freshPull(_ id: AgentID) async -> ThreadPullRequest? {
        await refresh(id, usingPassAnswer: false)
    }

    private func refresh(_ id: AgentID, usingPassAnswer: Bool) async -> ThreadPullRequest? {
        if let running = refreshes[id] { return await running.value }
        let running = Task { await ask(id, usingPassAnswer: usingPassAnswer) }
        refreshes[id] = running
        let found = await running.value
        refreshes[id] = nil
        return found
    }

    private func ask(_ id: AgentID, usingPassAnswer: Bool) async -> ThreadPullRequest? {
        guard !lookups.contains(id), let state = workspace, let agent = state.agents.first(where: { $0.id == id }) else { return nil }
        let cwd = Self.cwd(of: agent, in: state)
        let askedBranch = agent.checkout?.branch ?? agent.worktreeBranch
        let found: ThreadPullRequest?
        if usingPassAnswer, let answer = passAnswers?[cwd] {
            // One checkout's cached answer serves only its branch: a thread that has since left it
            // reuses neither a stale nil nor a headless answer about another branch. What names its
            // head still shares; whether it attaches is the desk's call.
            if let asked = answer.branch, let branch = askedBranch, asked != branch,
               answer.link == nil || answer.link?.headRefName.isEmpty == true { return nil }
            found = answer.link
        } else {
            lookups.insert(id)
            asked += 1
            let order = asked
            do {
                let answer = try await hosting.lookup(cwd)
                lookups.remove(id)
                // A lookup that started later has the newer answer, whichever returns first —
                // but only for its own branch. A concurrent nil or headless answer about another
                // branch is discarded, never adopted: B must not erase A.
                if let newer = passAnswers?[cwd], newer.asked > order {
                    if let asked = newer.branch, let branch = askedBranch, asked != branch,
                       newer.link == nil || newer.link?.headRefName.isEmpty == true { return nil }
                    found = newer.link
                } else {
                    passAnswers?[cwd] = (order, answer, askedBranch)
                    found = answer
                }
            } catch {
                // Nothing was learned: an open link stays open, so the poll asks again.
                lookups.remove(id)
                // A GitHub Enterprise pull request is no link here, but a run still keeps its address.
                if let other = (error as? PullRequestLookupFailure)?.elsewhere, server?.isRunBranch(id, other.headRefName) == true,
                   await hosting.knowsHost(other.host, cwd) {
                    server?.runPullRequestSeen(id, url: other.url, head: other.headRefName)
                }
                // Offline, rate-limited, gh missing: without an open link to keep, the poll asks only
                // a budgeted few times more, on every automatic path alike.
                if links[id]?.isOpen != true { lookupFailures[id, default: 0] += 1 }
                // A failure may hide a replacement pull request: a cached closure is rechecked until
                // GitHub answers, instead of resting stale.
                if links[id]?.state == .closed { staleClosures.insert(id) }
                // A failure matters when the work is in review — or when it leaves an active
                // worker anything to invalidate: a cached link, or persisted readiness (a recorded
                // pull request or review mark) that survives a restart without an in-memory link.
                // Either way the desk decides (recorded checks or a readiness mark).
                let works = state.agents.compactMap { $0.orchestrator?.work(of: id) }
                let workerStates = works.map(\.state)
                let recorded = works.contains { $0.pullRequest != nil || $0.reviewMark != nil }
                if workerStates.contains(.inReview)
                    || ((links[id] != nil || recorded) && workerStates.contains(where: { $0 == .waiting || $0 == .working || $0 == .needsYou })) {
                    server?.orchestratorDesk?.pullRequestLookupFailed(id)
                    if links[id] == nil, lookupFailures[id, default: 0] <= Self.lookupRetries {
                        polled.remove(id)
                    }
                }
                // A loop's Build thread may have no link to keep it in the poll.
                if await server?.loopBuildLookupFailed(id) == true { polled.remove(id) }
                return nil
            }
        }
        // The answer is about the checkout asked in: moved meanwhile, it belongs to nobody.
        guard let now = workspace, let current = now.agents.first(where: { $0.id == id }),
              Self.cwd(of: current, in: now) == cwd else { return nil }
        // A merge of the exact recorded pull request settles wherever the checkout is — even on base
        // after a switch — so confirmed identity passes every discard below. Nothing else about
        // another branch does.
        let recorded = found.map { Self.isRecordedMerge($0, for: id, in: now) } == true
        if !recorded {
            // Same directory, another branch: a "no pull request" for the branch left says nothing about
            // this one, and an answer naming no head can't be proven for it either — an empty head never
            // attaches or settles another branch. Both are discarded before any callback, keeping the exact
            // previously owned pull request tracking. What names its head still records below; whether it
            // attaches is the desk's call. What the records can't prove a switch records as before.
            if let asked = askedBranch, let branch = current.checkout?.branch ?? current.worktreeBranch, asked != branch,
               found == nil || found?.headRefName.isEmpty == true { return nil }
            // A switch to base in the same directory leaves the cwd unchanged: an answer for the old
            // feature branch must not follow the thread there and attach to its work. A rename from one
            // feature branch to another still records.
            if let found, Self.isBaseBranchNow(current, spaces: now.spaces, otherThan: found.headRefName) { return nil }
        }
        lookupFailures[id] = nil
        staleClosures.remove(id)
        if links[id] != found {
            links[id] = found
            hosting.changed()
        }
        if let found, found.isOpen { seenOpen[id] = found.ref }
        // A loop's Build thread: its pull request moves the cycle (review, then Reflect).
        server?.loopPullRequestSeen(id, found)
        // An Orchestrator's worker: a merge settles its work and closes it, whatever Close threads on merge says.
        server?.orchestratorDesk?.pullRequestSeen(id, found)
        // Before the close below, which may delete the thread.
        if let found { server?.runPullRequestSeen(id, url: found.ref.url, head: found.headRefName) }
        await closeIfMerged(id)
        return found
    }

    private func resumePollWait(id: UUID? = nil) {
        guard let current = pollWait else { return }
        if let id, current.id != id { return }
        pollWait = nil
        current.continuation.resume()
    }

    /// Reset adaptive backoff and wake the polling loop immediately when an Orchestrator
    /// PR enters a time-sensitive state (turn ended, review marked, lead rested).
    func nudgeOrchestratorObservation() {
        observationSchedule.nudge()
        let hasUrgent = workspace.map {
            let targets = Self.urgentOrchestratorTargets(in: $0, links: links, stale: staleClosures)
            return !targets.local.isEmpty || !targets.remote.isEmpty
        } ?? false
        guard hasUrgent else { return }
        if pollWait != nil {
            resumePollWait()
        } else {
            pendingNudge = true
        }
    }

    /// Wait for `seconds`, exiting promptly on cancellation or an explicit nudge. Every
    /// wait carries a unique fence ID so a stale timer or cancellation from an earlier wait
    /// can never resume a later wait or spin the loop.
    func waitForNextPoll(_ seconds: TimeInterval) async {
        if Task.isCancelled { return }
        if pendingNudge {
            pendingNudge = false
            return
        }
        let clamped = max(0, seconds)
        guard clamped > 0 else { return }
        let waitID = UUID()
        let sleepFn = pollSleep ?? { duration in
            try? await Task.sleep(for: .seconds(duration))
        }
        let timer = Task { @MainActor [weak self] in
            await sleepFn(clamped)
            guard !Task.isCancelled else { return }
            self?.resumePollWait(id: waitID)
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if Task.isCancelled {
                    continuation.resume()
                    return
                }
                if self.pendingNudge {
                    self.pendingNudge = false
                    continuation.resume()
                    return
                }
                self.resumePollWait()
                self.pollWait = (waitID, continuation)
            }
        } onCancel: {
            timer.cancel()
            Task { @MainActor [weak self] in
                self?.resumePollWait(id: waitID)
            }
        }
        timer.cancel()
        resumePollWait(id: waitID)
    }

    /// The poll: full pass every `pollInterval` (180s), plus fast adaptive observation for
    /// active Orchestrator PRs waiting on checks, mergeability, discovery, or landing.
    @discardableResult
    public func startPolling() -> Task<Void, Never> {
        Task { @MainActor [weak self] in
            guard let self else { return }
            var lastFullPoll = self.now()
            while !Task.isCancelled {
                let fullInterval = self.fullPollIntervalOverride ?? Self.pollIntervalSeconds
                let untilFull = max(0, fullInterval - self.now().timeIntervalSince(lastFullPoll))
                let hasUrgent = self.workspace.map {
                    let targets = Self.urgentOrchestratorTargets(in: $0, links: self.links, stale: self.staleClosures)
                    return !targets.local.isEmpty || !targets.remote.isEmpty
                } ?? false
                let wait = hasUrgent
                    ? min(self.observationSchedule.nextInterval(hasUrgentWork: true), untilFull)
                    : untilFull
                await self.waitForNextPoll(wait)
                if Task.isCancelled { break }
                if self.now().timeIntervalSince(lastFullPoll) >= fullInterval {
                    await self.poll()
                    lastFullPoll = self.now()
                } else {
                    await self.pollOrchestratorActive()
                }
            }
        }
    }

    /// Targeted fast poll for Orchestrator workers in time-sensitive PR states (pending checks,
    /// unknown mergeability, undiscovered PR in review, active verification, or ready-to-merge
    /// awaiting observed landing). Never touches ordinary non-orchestrator threads.
    func pollOrchestratorActive() async {
        guard !Task.isCancelled, let state = workspace else { return }
        let targets = Self.urgentOrchestratorTargets(in: state, links: links, stale: staleClosures)
        guard !targets.local.isEmpty || !targets.remote.isEmpty else { return }
        let linksBefore = links
        let failuresBefore = lookupFailures
        passAnswers = [:]
        var attemptedLocal = 0
        var failedLocal = 0
        for agent in state.agents where targets.local.contains(agent.id) {
            if Task.isCancelled { break }
            guard GitWorktree.isRepo(Self.cwd(of: agent, in: state)) else { continue }
            attemptedLocal += 1
            polled.insert(agent.id)
            _ = await automaticRefresh(agent.id, usingPassAnswer: true)
            if lookupFailures[agent.id, default: 0] > failuresBefore[agent.id, default: 0] {
                failedLocal += 1
            }
        }
        passAnswers = nil
        var attemptedRemote = 0
        var failedRemote = 0
        var remoteChanged = false
        if !Task.isCancelled, !targets.remote.isEmpty {
            let refresher: (@MainActor (AgentID, Int) async -> (changed: Bool, failed: Bool))? = remotePullRefresher
                ?? server?.orchestratorDesk.map { desk in { lead, work in await desk.refreshRemotePull(lead, work) } }
            if let refresher {
                for target in targets.remote {
                    if Task.isCancelled { break }
                    attemptedRemote += 1
                    let outcome = await refresher(target.lead, target.work)
                    if outcome.changed { remoteChanged = true }
                    if outcome.failed { failedRemote += 1 }
                }
            }
        }
        let localChanged = targets.local.contains { links[$0] != linksBefore[$0] }
        let totalAttempted = attemptedLocal + attemptedRemote
        let totalFailed = failedLocal + failedRemote
        let allFailed = totalAttempted > 0 && totalFailed == totalAttempted
        observationSchedule.recordObservation(changed: localChanged || remoteChanged, failed: allFailed)
    }

    struct UrgentRemoteTarget: Hashable, Sendable {
        let lead: AgentID
        let work: Int
    }

    /// Orchestrator PRs that benefit from fast observation: pending checks, unknown mergeability,
    /// in-review changes with no PR yet, active verification, or ready-to-merge awaiting landing.
    /// Stopped leads, closed/merged PRs, and settled drafts/holds stay on the idle cadence.
    nonisolated static func urgentOrchestratorTargets(in state: ShepherdState,
                                                      links: [AgentID: ThreadPullRequest],
                                                      stale: Set<AgentID> = [])
        -> (local: Set<AgentID>, remote: [UrgentRemoteTarget]) {
        let watched = watchedWorkers(in: state, links: links, stale: stale)
        var local: Set<AgentID> = []
        var remote: [UrgentRemoteTarget] = []
        for leadAgent in state.agents {
            guard let lead = leadAgent.orchestrator, !lead.stopped else { continue }
            for item in lead.work where item.kind == .change && !item.needsOutcomeValidation {
                if item.placement?.remote != nil {
                    guard item.state == .inReview else { continue }
                    if isUrgentPullState(item.pullRequest, reviewMark: item.reviewMark, state: item.state) {
                        remote.append(UrgentRemoteTarget(lead: leadAgent.id, work: item.id))
                    }
                    continue
                }
                guard let thread = item.threadID, watched.contains(thread) else { continue }
                let pull = item.pullRequest ?? links[thread]?.orchestratorPull
                if isUrgentPullState(pull, reviewMark: item.reviewMark, state: item.state) {
                    local.insert(thread)
                }
            }
        }
        return (local, remote)
    }

    private nonisolated static func isUrgentPullState(_ pull: OrchestratorPullRequest?,
                                                      reviewMark: OrchestratorReviewMark?,
                                                      state: OrchestratorWork.State) -> Bool {
        switch state {
        case .inReview:
            guard let pull else { return true }
            guard !pull.merged, pull.availability != .closed else { return false }
            if pull.checks == .pending || pull.checks == nil || pull.mergeable == .unknown { return true }
            if reviewMark?.action == .readyToMerge { return true }
            if reviewMark?.action == .verifying, reviewMark?.waitingOn == nil { return true }
            return false
        case .working:
            guard let pull, !pull.merged, pull.availability != .closed else { return false }
            return pull.checks == .pending || pull.mergeable == .unknown
        default:
            return false
        }
    }

    /// Every thread once per run, then only those with an open pull request, a merged one kept open,
    /// or an Orchestrator worker watched for one; then loops' open pull requests whose Build thread is
    /// gone. A merge can't be undone, so a kept thread is only checked on this Mac, and asked about
    /// again when nothing there keeps it. A watched worker gh stops answering for rests past a small
    /// failure budget, until an answer or an explicit refresh. A closed link a failure left stale is
    /// asked about again until GitHub confirms it. A stopped lead's workers wait for their first ask
    /// until it resumes.
    public func poll() async {
        guard !Task.isCancelled, let state = workspace else { return }
        // Deleted threads' links go with them.
        let ids = Set(state.agents.map(\.id))
        for id in Set(links.keys).union(closeNotes.keys).union(polled) where !ids.contains(id) { forget(id) }
        passAnswers = [:]
        let watched = Self.watchedWorkers(in: state, links: links, stale: staleClosures)
        for agent in state.agents where state.isOrdinaryThread(agent) {
            if Task.isCancelled { break }
            let id = agent.id
            let lookedUp = polled.contains(id)
            guard !lookedUp || links[id]?.isOpen == true || closeNotes[id] != nil || watched.contains(id) else { continue }
            // A stopped lead rests: its workers wait for their first ask until it resumes (an explicit
            // refresh still asks). Threads already heard, and open links and kept merge notes, poll on.
            if !lookedUp, links[id]?.isOpen != true, closeNotes[id] == nil, Self.stoppedLeadRests(id, in: state) { continue }
            polled.insert(id)
            guard GitWorktree.isRepo(Self.cwd(of: agent, in: state)) else { continue }
            if lookedUp, links[id]?.state == .merged, !watched.contains(id) {
                // Asked afresh before the close, as the branch may have a new pull request by now.
                guard !closing.contains(id), await closeTarget(id) != nil else { continue }
                if Task.isCancelled { break }
                await refresh(id)
            } else {
                // A watched worker keeps asking past a merged link too: its checkout may have a
                // new pull request by now, and settling it is the desk's job either way.
                _ = await automaticRefresh(id, usingPassAnswer: true)
            }
        }
        passAnswers = nil
        guard !Task.isCancelled, let server else { return }
        await server.orchestratorDesk?.pollRemotePulls()
        for orphan in await server.orphanedLoopPullRequests() {
            guard !Task.isCancelled else { return }
            // gh couldn't say: the cycle stays as it is until the next poll.
            guard let link = try? await hosting.lookupURL(orphan.url, orphan.cwd) else { continue }
            await server.orphanedLoopPullRequestSeen(orphan, link)
        }
    }

    /// Orchestrator workers whose pull request may still appear or merge: a change, active or in
    /// review, on a branch of its own, whose lead still runs. A worker's pull request is often opened
    /// outside its own turn — by the Orchestrator for a worker without `gh` auth, or by the person —
    /// so looking it up once is not enough. What counts is the thread's own checkout: the recorded
    /// `OrchestratorWork.branch` never qualifies one, since a move to the main checkout or a switch to
    /// base leaves it stale while the thread's record tells the truth. A closed pull request in review
    /// stays closed until the lead acts, so it is not asked about again — unless a failed lookup left
    /// it stale, which is rechecked until GitHub answers, or the closure is unrelated to the open
    /// pull request the work still owns, whose merge must still be discovered (an explicit refresh
    /// still may either way).
    nonisolated static func watchedWorkers(in state: ShepherdState, links: [AgentID: ThreadPullRequest],
                                            stale: Set<AgentID> = []) -> Set<AgentID> {
        let agents = Dictionary(state.agents.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var watched: Set<AgentID> = []
        for lead in state.agents where lead.orchestrator != nil {
            guard lead.orchestrator?.stopped != true else { continue }
            for item in lead.orchestrator?.work ?? [] {
                guard let thread = item.threadID, item.kind == .change,
                      [.working, .inReview].contains(item.state),
                      item.state == .working || links[thread]?.state != .closed || stale.contains(thread)
                      || Self.unrelatedClosureHidesOpenWork(item: item, link: links[thread]),
                      let agent = agents[thread], Self.isFeatureBranchCheckout(agent, spaces: state.spaces) else { continue }
                watched.insert(thread)
            }
        }
        return watched
    }

    /// Whether a cached closure must not silence the poll: the work still owns an open pull
    /// request of another identity, whose merge must still be discovered. A closure of the
    /// owned pull request itself rests, as before.
    nonisolated static func unrelatedClosureHidesOpenWork(item: OrchestratorWork, link: ThreadPullRequest?) -> Bool {
        guard let link, link.state == .closed, let owned = item.pullRequest, owned.availability != .closed else { return false }
        return owned.number != link.ref.number || owned.url != link.ref.url
    }

    /// Whether the thread is an Orchestrator worker whose lead is stopped: its watch rests until the
    /// lead resumes (an explicit refresh still asks).
    nonisolated static func stoppedLeadRests(_ id: AgentID, in state: ShepherdState) -> Bool {
        state.agents.contains {
            guard let lead = $0.orchestrator, lead.stopped else { return false }
            return lead.work(of: id) != nil
        }
    }

    /// Whether the thread sits on a branch of its own: in a worktree of its own whose actual branch —
    /// as the host last read it, else as recorded — isn't its base. Recorded state only, never git, so
    /// it runs on any queue; the lookup itself then follows the live HEAD. With no base recorded, only
    /// main and master read as base, as elsewhere.
    nonisolated static func isFeatureBranchCheckout(_ agent: Agent, spaces: [Space]) -> Bool {
        guard agent.worktreePath != nil else { return false }
        guard let branch = agent.checkout?.branch ?? agent.worktreeBranch else { return false }
        guard let base = agent.worktreeBase ?? spaces.first(where: { $0.id == agent.spaceID })?.worktreeBase else {
            return branch != "main" && branch != "master"
        }
        return BranchCardGitReader.baseName(base) != branch
    }

    /// Whether the answer confirms the exact pull request the work already records — same number and
    /// address, seen merged. Identity, not the head: it passes the switch discards above so the
    /// desk's recorded merge settles wherever the checkout is.
    nonisolated static func isRecordedMerge(_ found: ThreadPullRequest, for id: AgentID, in state: ShepherdState) -> Bool {
        guard found.state == .merged else { return false }
        guard let recorded = state.agents.compactMap(\.orchestrator).compactMap({ $0.work(of: id)?.pullRequest }).first else { return false }
        return recorded.number == found.ref.number && recorded.url == found.ref.url
    }

    /// Whether the thread now sits on a base branch while `head` names another: the answer belongs
    /// to a checkout it left, so it is discarded before any callback can attach or settle it. What
    /// the records cannot prove a base — a rename still being read, a checkout never read — records
    /// as before.
    nonisolated static func isBaseBranchNow(_ agent: Agent, spaces: [Space], otherThan head: String) -> Bool {
        guard agent.worktreePath != nil, !head.isEmpty,
              let branch = agent.checkout?.branch ?? agent.worktreeBranch,
              branch != head else { return false }
        return !isFeatureBranchCheckout(agent, spaces: spaces)
    }

    /// A deleted thread's link goes with it.
    public func forget(_ id: AgentID) {
        let had = links.removeValue(forKey: id) != nil
        let noted = closeNotes.removeValue(forKey: id) != nil
        seenOpen.removeValue(forKey: id)
        polled.remove(id)
        lookupFailures[id] = nil
        staleClosures.remove(id)
        if had || noted { hosting.changed() }
    }

    /// With the switch on, a worktree thread whose pull request merged (seen open first, this
    /// run) is deleted with its worktree, its local branch and its branch on GitHub. A thread
    /// that is running, asking, whose checkout another thread uses, or whose checkout holds work
    /// GitHub doesn't have stays, with a note.
    public func closeIfMerged(_ id: AgentID) async {
        guard !closing.contains(id) else { return }
        closing.insert(id)
        defer { closing.remove(id) }
        guard let target = await closeTarget(id), let server else { return }
        let (agent, link, proof) = target
        let branch = proof.branch
        pendingRemoval[id] = target
        defer { pendingRemoval[id] = nil }
        let keptBranch: String?
        do {
            keptBranch = try await hosting.removeWorktreeAgent(id)
        } catch {
            noteKeptOpen(agent, link: link, reason: (error as? RemoteCreateAgentError)?.message ?? (error as? OrchestratorRefusal)?.description ?? error.localizedDescription)
            return
        }
        // GitHub may have deleted it on merge already; the forge deletes only a merged, same-repo head.
        var remote = "its branch on GitHub"
        if case .failure(let error) = await server.forge(.deleteBranch(ref: link.ref)), !error.message.contains("Reference does not exist") {
            remote = "the branch on GitHub was kept (\(error.message))"
        }
        forget(id)
        hosting.closed(agent, link, branch, remote, keptBranch)
    }

    /// Bridge the host's ID-only removal hook without taking a second baseline.
    /// The exact observed proof is usable once and only during this close.
    private var pendingRemoval: [AgentID: (Agent, ThreadPullRequest, GitWorktree.AutomaticClose)] = [:]

    fileprivate func removeVerified(_ id: AgentID) async throws -> String? {
        guard let server, let (agent, link, proof) = pendingRemoval.removeValue(forKey: id) else {
            throw OrchestratorRefusal("No verified merge to close.")
        }
        return try await server.retireAutomatically(.init(agent: agent, checkout: proof)) {
            server.pullRequestLinks === self && self.hosting.closeOnMerge() && self.links[id] == link
                && self.seenOpen[id] == link.ref
        }
    }

    /// The merged thread that can close now, checked on this Mac alone; one that must stay is noted.
    private func closeTarget(_ id: AgentID) async -> (Agent, ThreadPullRequest, GitWorktree.AutomaticClose)? {
        guard hosting.closeOnMerge(), let link = links[id], link.state == .merged,
              seenOpen[id] == link.ref, let server,
              let agent = server.state.agents.first(where: { $0.id == id }), let branch = agent.worktreeBranch,
              let repo = server.state.spaces.first(where: { $0.id == agent.spaceID })?.path else { return nil }
        let path = agent.worktreePath ?? GitWorktree.destination(repo: repo, branch: branch)
        if let reason = Self.closeBlocker(agent, link: link, branch: branch) {
            noteKeptOpen(agent, link: link, reason: reason)
            return nil
        }
        let proof: GitWorktree.AutomaticClose
        do {
            proof = try await Task.detached {
                try GitWorktree.AutomaticClose(repo: repo, path: path, branch: branch, pushedHead: link.headRefOid,
                                              policy: .mergedPullRequest)
            }.value
        } catch {
            noteKeptOpen(agent, link: link, reason: error.localizedDescription)
            return nil
        }
        guard hosting.closeOnMerge(), links[id] == link, seenOpen[id] == link.ref else { return nil }
        // The checks took a moment: a turn that started meanwhile keeps it.
        if let now = server.state.agents.first(where: { $0.id == id })?.status, now == .working || now == .blocked {
            noteKeptOpen(agent, link: link, reason: now == .working ? "it's running" : "it's waiting on your answer")
            return nil
        }
        // Before the thread is retired: a fork or another thread in the checkout keeps both.
        do { try server.verifyWorktreeUnused(path, except: id) } catch {
            noteKeptOpen(agent, link: link, reason: "another thread uses its checkout")
            return nil
        }
        return (agent, link, proof)
    }

    /// The folder a thread's lookups run in: its pane's, else its space's.
    static func cwd(of agent: Agent, in state: ShepherdState) -> String {
        state.tabs.first { $0.id == agent.tabID }?.layout.firstLeaf.cwd
            ?? state.spaces.first { $0.id == agent.spaceID }?.path
            ?? NSHomeDirectory()
    }

    /// Eligibility before the off-queue checkout inspection.
    private static func closeBlocker(_ agent: Agent, link: ThreadPullRequest, branch: String) -> String? {
        switch agent.status {
        case .working: return "it's running"
        case .blocked: return "it's waiting on your answer"
        case .idle, .done: break
        }
        guard link.headRefName == branch else { return "its pull request is for \(link.headRefName), not \(branch)" }
        // Only a worktree Shepherd made: one in its support folder, or an old one at the sibling it used to make.
        let ours = agent.worktreePath.map { worktree in
            let root = PiHome.canonical(ShepherdPaths.supportDirectory().appendingPathComponent("worktrees").path)
            return PiHome.canonical(worktree).hasPrefix(root + "/")
        } ?? true
        guard ours else { return "Shepherd didn't create its worktree" }
        return nil
    }

    /// Keeps the thread and says why, once per reason.
    private func noteKeptOpen(_ agent: Agent, link: ThreadPullRequest, reason: String) {
        guard closeNotes[agent.id] != reason else { return }
        closeNotes[agent.id] = reason
        hosting.changed()
        hosting.keptOpen(agent, link, reason)
    }
}
