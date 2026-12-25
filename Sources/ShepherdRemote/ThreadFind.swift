import Foundation
import Observation
import ShepherdProtocol

/// Find in a thread (⌘F on the Mac and iPad): the bar's query, the turns whose words hold it, and the one the reader was taken to.
///
/// It matches what ⌘K's conversation search matches (`TranscriptSearch`): what the person and the agent said, never thinking or
/// tool output. A match is a turn, not each place in one: the thread brings a turn to its top, so stepping through ten mentions in
/// one reply would not move. Matches run newest first, from the tail the reader starts at: ↩ goes back through the thread (older),
/// ⇧↩ comes forward (newer), and either wraps at the end.
@MainActor
@Observable
public final class ThreadFind {
    public struct Match: Equatable, Sendable {
        /// The row the thread scrolls to.
        public let rowID: String
        /// A message of that row that says the query: what the thread's finder loads older pages until it holds.
        public let entryID: String

        public init(rowID: String, entryID: String) {
            self.rowID = rowID
            self.entryID = entryID
        }
    }

    public private(set) var isOpen = false
    public var query = ""
    public private(set) var matches: [Match] = []
    /// The match the reader was last taken to, by index into `matches`; nil until ↩ or ⇧↩.
    public private(set) var current: Int?
    public var currentRowID: String? { current.map { matches[$0].rowID } }
    /// Counts the times the bar was asked for, so an open bar asked again gives its field the keyboard again.
    public private(set) var openRequests = 0

    /// Older pages loaded for the search since the bar opened (`loadHistory`).
    @ObservationIgnored private var pagesLoaded = 0
    /// The store's row structure the matches were last taken from.
    @ObservationIgnored private var matchedRevision: Int?

    public init() {}

    public func open() {
        isOpen = true
        openRequests &+= 1
        pagesLoaded = 0
    }

    /// Closes the bar, keeping its query for the next ⌘F.
    public func close() {
        isOpen = false
        current = nil
    }

    /// Matches the query again over `rows` (the thread's rows, oldest first). The reader stays on the turn they were taken to while
    /// it still matches.
    public func refresh(rows: [NativeThreadRow]) {
        let on = currentRowID
        let next = Self.matches(of: query, in: rows)
        if next != matches { matches = next }
        let index = on.flatMap { id in next.firstIndex { $0.rowID == id } }
        if index != current { current = index }
    }

    /// Matches again over the rows `store` holds, as the thread lists them (`listed`): when `force`d (a new query, the bar
    /// opening), when its rows changed, or while no turn runs (a reply that finishes changes its words under the same rows).
    public func refresh(from store: NativeThreadStore, force: Bool, listed: ([NativeThreadRow]) -> [NativeThreadRow]) {
        guard force || store.rowStructureRevision != matchedRevision || !store.running else { return }
        matchedRevision = store.rowStructureRevision
        refresh(rows: listed(store.rows))
    }

    /// A search reads the whole thread, not only the pages a reader at the tail has loaded: while the bar has a query, this loads
    /// the next page older than `store` holds, at most `pageLimit` since the bar opened (as the thread's finder stops). Run it again
    /// whenever `store.olderCursor` changes, and it loads the page after.
    public func loadHistory(from store: NativeThreadStore, pageLimit: Int) async {
        guard isOpen, !query.isEmpty, store.olderCursor != nil, pagesLoaded < pageLimit else { return }
        pagesLoaded += 1
        await store.loadOlder()
    }

    /// The next match (`forward`, older) or the previous one (newer), wrapping at either end; nil when nothing matches. From no
    /// match yet, ↩ takes the newest and ⇧↩ the oldest.
    @discardableResult
    public func step(forward: Bool) -> Match? {
        let count = matches.count
        guard count > 0 else { return nil }
        let next = current.map { (($0 + (forward ? 1 : -1)) % count + count) % count } ?? (forward ? 0 : count - 1)
        current = next
        return matches[next]
    }

    /// What the bar says beside the field: nothing for an empty query, "No matches", "12 matches" before the first step, then
    /// "3 of 12".
    public var countText: String {
        guard !query.isEmpty else { return "" }
        guard !matches.isEmpty else { return "No matches" }
        if let current { return "\(current + 1) of \(matches.count)" }
        return matches.count == 1 ? "1 match" : "\(matches.count) matches"
    }

    /// The turns of `rows` (oldest first) whose words hold `query`, newest first, each with the first of its messages that does.
    public static func matches(of query: String, in rows: [NativeThreadRow]) -> [Match] {
        guard !query.isEmpty else { return [] }
        let needle = TranscriptSearch.Needle(query)
        var found: [Match] = []
        for row in rows.reversed() {
            let said = row.turn.messages.first { message in
                let texts = message.blocks.compactMap { $0.kind == .text ? $0.text : nil }
                return TranscriptSearch.said(role: message.role, texts: texts).contains(where: needle.isIn)
            }
            if let said { found.append(Match(rowID: row.id, entryID: said.entryID)) }
        }
        return found
    }
}
