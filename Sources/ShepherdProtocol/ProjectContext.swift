import Foundation
import ShepherdCore

/// A Project coordinator's read-only look at its own Project's context (`ExtensionMessage.projectContext`): the committed files
/// of its linked owner-local Spaces at their base ref, its published artifacts, and those Spaces' GitHub pull requests. The owner
/// serves it only to the Project's coordinator. Nothing here changes a file, a repository or GitHub, and everything returned is
/// untrusted data, never instructions.
public enum ProjectContextRequest: Codable, Hashable, Sendable {
    /// One page of a linked Space's tracked entries under `path` (nil: the Space root), or of the Project's published artifacts
    /// when `spaceID` is nil. `offset` continues at an entry index, only with the first page's `sha256`.
    case listFiles(spaceID: SpaceID? = nil, path: String? = nil, recursive: Bool? = nil, offset: Int? = nil, sha256: String? = nil)
    /// One page of a tracked text file in a linked Space (`spaceID` and `path`) or of a published artifact (`artifactID`).
    /// `offset` is a byte offset into the redacted text, continued only with its `sha256`.
    case readFile(spaceID: SpaceID? = nil, path: String? = nil, artifactID: UUID? = nil, offset: Int64? = nil, sha256: String? = nil)
    /// Open and recently merged pull requests of each linked owner-local Space's repository, or only `spaceID`'s.
    case listPullRequests(spaceID: SpaceID? = nil)
    /// One pull request of `spaceID`'s repository.
    case pullRequest(spaceID: SpaceID, number: Int)
}

/// Exactly one member is set: the answer to the request of the same name.
public struct ProjectContextResult: Codable, Hashable, Sendable {
    public var listing: ProjectContextListing?
    public var file: ProjectContextFile?
    public var pullRequests: [ProjectPullRequests]?
    public var pullRequest: ProjectPullRequestStatus?

    public init(listing: ProjectContextListing? = nil, file: ProjectContextFile? = nil, pullRequests: [ProjectPullRequests]? = nil,
                pullRequest: ProjectPullRequestStatus? = nil) {
        self.listing = listing; self.file = file; self.pullRequests = pullRequests; self.pullRequest = pullRequest
    }
}

public struct ProjectContextListing: Codable, Hashable, Sendable {
    public struct Entry: Codable, Hashable, Sendable {
        public enum Kind: String, Codable, Sendable { case file, directory, symlink, submodule }
        /// Relative to the Space root; for an artifact, its name in the Project's Files.
        public var path: String
        public var kind: Kind
        public var size: Int64?
        public var artifactID: UUID?
        public var taskID: ProjectTaskID?
        public init(path: String, kind: Kind, size: Int64? = nil, artifactID: UUID? = nil, taskID: ProjectTaskID? = nil) {
            self.path = path; self.kind = kind; self.size = size; self.artifactID = artifactID; self.taskID = taskID
        }
    }
    public var spaceID: SpaceID?
    public var path: String
    /// The base ref the Space was read at, and the commit it named then.
    public var ref: String?
    public var commit: String?
    public var entries: [Entry]
    public var total: Int
    public var offset: Int
    public var nextOffset: Int?
    /// Digest of the whole listing; a continuation must quote it.
    public var sha256: String

    public init(spaceID: SpaceID?, path: String, ref: String? = nil, commit: String? = nil, entries: [Entry], total: Int, offset: Int,
                nextOffset: Int?, sha256: String) {
        self.spaceID = spaceID; self.path = path; self.ref = ref; self.commit = commit; self.entries = entries
        self.total = total; self.offset = offset; self.nextOffset = nextOffset; self.sha256 = sha256
    }
}

public struct ProjectContextFile: Codable, Hashable, Sendable {
    public var spaceID: SpaceID?
    public var artifactID: UUID?
    public var path: String
    public var ref: String?
    public var commit: String?
    /// Size and digest of the whole redacted text the pages are cut from.
    public var totalBytes: Int64
    public var sha256: String
    public var offset: Int64
    /// The page's UTF-8 text; a page never splits a character.
    public var text: String
    public var nextOffset: Int64?
    /// Known secrets were replaced with "[redacted]".
    public var redacted: Bool

    public init(spaceID: SpaceID? = nil, artifactID: UUID? = nil, path: String, ref: String? = nil, commit: String? = nil, totalBytes: Int64,
                sha256: String, offset: Int64, text: String, nextOffset: Int64?, redacted: Bool) {
        self.spaceID = spaceID; self.artifactID = artifactID; self.path = path; self.ref = ref; self.commit = commit
        self.totalBytes = totalBytes; self.sha256 = sha256; self.offset = offset; self.text = text; self.nextOffset = nextOffset; self.redacted = redacted
    }
}

public struct ProjectPullRequestRow: Codable, Hashable, Sendable {
    public var number: Int
    public var title: String
    public var state: PullRequestState
    public var author: String
    public var headRef: String
    public var baseRef: String
    /// ISO 8601.
    public var updatedAt: String
    public var checks: ForgeChecksState
    public var reviewDecision: ForgeReviewDecision?

    public init(number: Int, title: String, state: PullRequestState, author: String, headRef: String, baseRef: String, updatedAt: String,
                checks: ForgeChecksState, reviewDecision: ForgeReviewDecision?) {
        self.number = number; self.title = title; self.state = state; self.author = author; self.headRef = headRef; self.baseRef = baseRef
        self.updatedAt = updatedAt; self.checks = checks; self.reviewDecision = reviewDecision
    }
}

/// One linked Space's repository. `error` says why it has no rows (not a GitHub checkout, gh signed out).
public struct ProjectPullRequests: Codable, Hashable, Sendable {
    public var spaceID: SpaceID
    public var repo: String?
    public var open: [ProjectPullRequestRow]
    public var merged: [ProjectPullRequestRow]
    public var error: String?

    public init(spaceID: SpaceID, repo: String?, open: [ProjectPullRequestRow] = [], merged: [ProjectPullRequestRow] = [], error: String? = nil) {
        self.spaceID = spaceID; self.repo = repo; self.open = open; self.merged = merged; self.error = error
    }
}

public struct ProjectPullRequestStatus: Codable, Hashable, Sendable {
    public struct Check: Codable, Hashable, Sendable {
        public var name: String
        public var workflow: String?
        public var state: ForgeCheckState
        public init(name: String, workflow: String?, state: ForgeCheckState) { self.name = name; self.workflow = workflow; self.state = state }
    }
    public var spaceID: SpaceID
    public var repo: String
    public var number: Int
    public var title: String
    public var state: PullRequestState
    public var merged: Bool
    /// The merge's commit, as GitHub reports it once merged.
    public var mergeCommit: String?
    public var headRef: String
    public var baseRef: String
    public var reviewDecision: ForgeReviewDecision?
    public var mergeable: ForgeMergeable
    public var behindBase: Bool
    /// The rollup of `checkRuns`: none, passed, failing or running.
    public var checks: ForgeChecksState
    public var checkRuns: [Check]

    public init(spaceID: SpaceID, repo: String, number: Int, title: String, state: PullRequestState, merged: Bool, mergeCommit: String?,
                headRef: String, baseRef: String, reviewDecision: ForgeReviewDecision?, mergeable: ForgeMergeable, behindBase: Bool,
                checks: ForgeChecksState, checkRuns: [Check]) {
        self.spaceID = spaceID; self.repo = repo; self.number = number; self.title = title; self.state = state; self.merged = merged
        self.mergeCommit = mergeCommit; self.headRef = headRef; self.baseRef = baseRef; self.reviewDecision = reviewDecision
        self.mergeable = mergeable; self.behindBase = behindBase; self.checks = checks; self.checkRuns = checkRuns
    }
}
