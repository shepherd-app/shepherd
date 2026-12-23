import Foundation
import ShepherdProtocol

// What a review screen draws, derived once per change: the changed files as list rows, the
// review's totals, and the requests a remote review makes. Shared
// by every client that reviews a host's changes (the iOS client today).

// MARK: Files

/// A changed file's status letter: M, A, D or R.
public enum ReviewFileStatus: String, Sendable, Hashable, CaseIterable {
    case modified, added, deleted, renamed

    public init(_ file: DiffFile) {
        if file.isNew { self = .added } else if file.isDeleted { self = .deleted } else if file.isRenamed { self = .renamed } else { self = .modified }
    }
}

/// One changed file as a list row (MobileChanges, the iPad file list): its name over its
/// directory, status, diff stat, viewed mark, and how many comments it carries.
public struct ReviewFileSummary: Identifiable, Equatable, Sendable {
    public let id: String
    public let path: String
    /// "App/iOS/" (with its slash), or "" at the repository's root.
    public let directory: String
    public let name: String
    public let status: ReviewFileStatus
    public let added: Int
    public let removed: Int
    public let hunks: Int
    public let isBinary: Bool
    public let comments: Int
    public let viewed: Bool

    public init(file: DiffFile, comments: Int, viewed: Bool) {
        id = file.id
        path = file.displayPath
        (directory, name) = reviewPathParts(file.displayPath)
        status = ReviewFileStatus(file)
        added = file.addedCount
        removed = file.removedCount
        hunks = file.hunks.count
        isBinary = file.isBinary
        self.comments = comments
        self.viewed = viewed
    }
}

/// "App/iOS/FleetView.swift" → ("App/iOS/", "FleetView.swift").
public func reviewPathParts(_ path: String) -> (directory: String, name: String) {
    guard let slash = path.lastIndex(of: "/") else { return ("", path) }
    return (String(path[...slash]), String(path[path.index(after: slash)...]))
}

/// The review's files, lines added and removed, and how many are viewed.
public struct ReviewTotals: Equatable, Sendable {
    public let files: Int
    public let added: Int
    public let removed: Int
    public let viewed: Int

    public init(files: Int, added: Int, removed: Int, viewed: Int) {
        self.files = files
        self.added = added
        self.removed = removed
        self.viewed = viewed
    }

    /// Viewed files as a share of all of them, 0 with none.
    public var progress: Double { files == 0 ? 0 : Double(viewed) / Double(files) }

    /// "3 files".
    public var filesText: String { "\(files) file\(files == 1 ? "" : "s")" }
    /// "1 of 3 viewed".
    public var viewedText: String { "\(viewed) of \(files) viewed" }
}

/// Each file's row and the totals, in the diff's order. Viewed marks and comments for files no
/// longer in the diff are ignored.
public func reviewSummaries(files: [DiffFile], comments: [ReviewComment], viewed: Set<String>) -> (rows: [ReviewFileSummary], totals: ReviewTotals) {
    let counts = comments.reduce(into: [String: Int]()) { $0[$1.fileID, default: 0] += 1 }
    let rows = files.map { ReviewFileSummary(file: $0, comments: counts[$0.id] ?? 0, viewed: viewed.contains($0.id)) }
    let totals = ReviewTotals(files: rows.count, added: rows.reduce(0) { $0 + $1.added }, removed: rows.reduce(0) { $0 + $1.removed },
                              viewed: rows.filter(\.viewed).count)
    return (rows, totals)
}

/// "working tree vs HEAD", or the reference a PR review diffed against.
public func reviewScopeText(pullRequest: Bool, reference: String?) -> String {
    guard let reference, !reference.isEmpty else { return pullRequest ? "the pull request" : "working tree vs HEAD" }
    return reference
}

/// Whether Request changes has anything to send: a line comment or an overall comment.
public func reviewHasNotes(comments: [ReviewComment], summary: String) -> Bool {
    !comments.isEmpty || !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
}

// MARK: Requests

public enum RemoteReviewError: Error, Equatable, CustomStringConvertible {
    case unexpectedReply
    case notReady
    case rejected(String)

    public var description: String {
        switch self {
        case .unexpectedReply: return "The host answered with something other than a review."
        case .notReady: return "The agent is not ready yet. Try again in a moment."
        case .rejected(let message): return message
        }
    }
}

/// The files and reference of a host's `review` reply.
public func remoteReviewFiles(_ result: RemoteAgentResult) throws -> (files: [DiffFile], reference: String?) {
    guard case .review(let data, let reference) = result else { throw RemoteReviewError.unexpectedReply }
    return (try JSONDecoder().decode([DiffFile].self, from: data), reference)
}

/// Sends `text` as the agent's next turn, the way the Mac sends a remote review: delivered now
/// when the agent is idle, as a follow-up when it is mid-turn.
public func remoteReviewSend(_ text: String, operationID: UUID = UUID(),
                             thread: (NativeThreadRequest) async throws -> NativeThreadResult) async throws {
    guard case .snapshot(let snapshot) = try await thread(.snapshot()), !snapshot.piSessionID.isEmpty else {
        throw RemoteReviewError.notReady
    }
    let result = try await thread(.send(expectedSessionID: snapshot.piSessionID, generation: snapshot.generation,
                                        operationID: operationID, text: text, delivery: .followUp))
    if case .failure(_, let message) = result { throw RemoteReviewError.rejected(message) }
}
