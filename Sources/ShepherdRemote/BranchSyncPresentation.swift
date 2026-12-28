import Foundation
import ShepherdProtocol

/// Where a branch stands against its own upstream, in the Changes row's words (BaseSync boards). Read only from
/// `BranchSyncStatus`: neither the base branch nor a picked comparison ever changes what this says. The read-only
/// status never proves a branch is new, so `publish` is never assigned; clients surface only what they can do
/// (the Mac's Push, named from a device).
public struct BranchSyncPresentation: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        /// Fast-forward only.
        case pull
        case push
        /// The branch has never been on origin.
        case publish
        /// Diverged: the person picks rebase or merge.
        case sync
        /// The upstream it tracks is gone.
        case fix

        public var title: String {
            switch self {
            case .pull: "Pull"
            case .push: "Push"
            case .publish: "Publish"
            case .sync: "Sync…"
            case .fix: "Fix…"
            }
        }
    }

    public var label: String
    public var action: Action?
    /// Why there is nothing to do here, for a tracking setup Shepherd only reads.
    public var note: String?

    public init(_ status: BranchSyncStatus) {
        let upstream = status.upstream.map(Self.shortName)
        switch (upstream, status.ahead, status.behind) {
        case (nil, _, _):
            // origin may already have a branch by this name: nothing here proves it is new.
            label = "No upstream"
            note = "No upstream is configured."
        case (let upstream?, nil, _), (let upstream?, _, nil):
            label = "\(upstream) is gone"
            action = .fix
        case (let upstream?, let ahead?, let behind?):
            switch (ahead, behind) {
            case (0, 0): label = "Up to date with \(upstream)"
            case (0, _): (label, action) = ("\(Self.commits(behind)) to pull from \(upstream)", .pull)
            case (_, 0): (label, action) = ("\(Self.commits(ahead)) to push", .push)
            default: (label, action) = ("\(Self.commits(ahead)) to push, \(behind) to pull", .sync)
            }
        }
    }

    /// "refs/remotes/origin/main" reads "origin/main".
    public static func shortName(_ ref: String) -> String {
        for prefix in ["refs/remotes/", "refs/heads/"] where ref.hasPrefix(prefix) { return String(ref.dropFirst(prefix.count)) }
        return ref
    }

    public static func commits(_ count: Int) -> String { "\(count) commit\(count == 1 ? "" : "s")" }
}

// MARK: Changed files

/// How a branch's Changes row reads. Line counts alone never call a checkout clean: a new empty or binary file adds no lines,
/// and an older host counts tracked files only.
public enum BranchChangesRow: Equatable, Sendable {
    case none
    /// "2 uncommitted files": what there is to say when no line counts show it.
    case files(String)
    case lines

    public init(additions: Int, deletions: Int, changedFiles: Int) {
        if additions + deletions > 0 { self = .lines }
        else if changedFiles > 0 { self = .files(Self.uncommitted(changedFiles)) }
        else { self = .none }
    }

    public static func uncommitted(_ files: Int) -> String { "\(files) uncommitted file\(files == 1 ? "" : "s")" }
}

// MARK: The base branch

/// "origin/main" reads "main": the branch a base names, wherever its copy is.
public func changesBaseBranch(_ base: String) -> String { base.hasPrefix("origin/") ? String(base.dropFirst("origin/".count)) : base }

/// The same base in any spelling, resolved as the engine resolves it: full refs compare as
/// themselves, "origin/…" reads "refs/remotes/origin/…" (remote-only, never a local namesake), and
/// anything else reads "refs/heads/…" (the engine tries local first). A local branch literally named
/// "origin/nightly" stays "refs/heads/origin/nightly", never origin's nightly.
public func changesCanonicalBase(_ ref: String) -> String {
    if ref.hasPrefix("refs/") { return ref }
    if ref.hasPrefix("origin/") { return "refs/remotes/" + ref }
    return "refs/heads/" + ref
}

/// The picker's "The PR's base"; nil on the base branch itself, whose open pull request (a release) is not this review's.
public func changesPullRequestBase(_ branches: ChangesBranches, branch: String?) -> String? {
    guard let base = branches.defaultBase, let branch, changesBaseBranch(base) == branch else { return branches.pullRequestBase }
    return nil
}

/// The base the space (or worktree) names when no such branch is here; nil when it resolves, or on the base branch itself.
public func changesMissingBase(_ overview: ChangesOverview, preference: String?) -> String? {
    guard let preference, !preference.isEmpty, overview.repository != nil, overview.defaultBase == nil,
          let branch = overview.branch, branch != changesBaseBranch(preference) else { return nil }
    return preference
}

/// What Changes opens on: the host's choice, but a feature branch whose base is missing says so
/// rather than quietly showing only its uncommitted files.
public func changesDefaultScope(_ overview: ChangesOverview, preference: String?) -> ChangesScope {
    changesMissingBase(overview, preference: preference) == nil ? overview.defaultScope : .branch(base: nil)
}

/// The way back from a comparison the reader picked: "Back to uncommitted" on the base branch, else the branch's own base. Nil when
/// `scope` is already the default. It changes only what is compared.
public struct ChangesComparisonReset: Equatable, Sendable {
    public var title: String
    public var scope: ChangesScope
    /// The base branch is being reviewed against another: its committed work is not there to commit again.
    public var onBase: Bool

    public init(title: String, scope: ChangesScope, onBase: Bool) {
        self.title = title
        self.scope = scope
        self.onBase = onBase
    }
}

public func changesComparisonReset(_ scope: ChangesScope?, overview: ChangesOverview?, preference: String?) -> ChangesComparisonReset? {
    guard case .branch(let base)? = scope, let overview else { return nil }
    if changesDefaultScope(overview, preference: preference) == .uncommitted {
        return ChangesComparisonReset(title: "Back to uncommitted", scope: .uncommitted, onBase: true)
    }
    guard let base else { return nil }
    // The picker carries full refs ("refs/remotes/origin/main") where the engine answers shorthand
    // ("origin/main"): the same base in either spelling is already home, never a way back.
    if let def = overview.defaultBase, changesCanonicalBase(base) == changesCanonicalBase(def) { return nil }
    guard let name = overview.defaultBase ?? preference else { return nil }
    return ChangesComparisonReset(title: "Back to \(name)", scope: .branch(base: nil), onBase: false)
}

/// "includes 3 uncommitted files": a manual review of the base branch reads the working tree too.
public func changesUncommittedNote(_ overview: ChangesOverview?) -> String? {
    guard let files = overview?.entries.first(where: { $0.scope == .uncommitted })?.files, files > 0 else { return nil }
    return "includes \(files) uncommitted file\(files == 1 ? "" : "s")"
}
