import Foundation
import Observation

/// Find in a page (⌘F over a focused Browser page, Mac and iPad): the bar's query and what the
/// page answered. The platform session owns the searching — `WKWebView.find` highlights and
/// steps — and reports back through `record(found:total:current:)`: whether anything matched,
/// how many matches the page's text holds, and which one the page's selection is on. The total
/// and current come from counting the page's text (`BrowserScripts.findCount`); a match
/// WebKit finds where that count cannot see (a shadow tree, a cross-origin frame) reports a
/// found with no total, and the bar says so instead of inventing a number.
@MainActor
@Observable
public final class BrowserFind {
    public private(set) var isOpen = false
    public var query = ""
    /// Counts the times the bar was asked for, so an open bar asked again gives its field the keyboard again.
    public private(set) var openRequests = 0
    /// Whether the current query has been searched yet (it is searched as the query changes, so
    /// this is only the moment between a keystroke and the page's answer).
    public private(set) var searched = false
    /// Whether the last search found anything.
    public private(set) var found = false
    /// How many matches the page's text held at the last search; nil when the count could not see them.
    public private(set) var total: Int?
    /// Which match the page's selection is on (1-based); nil until one is reported.
    public private(set) var current: Int?

    public init() {}

    public func open() {
        isOpen = true
        openRequests &+= 1
    }

    /// Closes the bar, keeping its query for the next ⌘F (and for ⌘G).
    public func close() {
        isOpen = false
        current = nil
    }

    /// A new query starts over: the old page's answer no longer describes it.
    public func resetForNewQuery() {
        searched = false
        found = false
        total = nil
        current = nil
    }

    /// A new document in the page: its answer went with the old one. The query stays, as a
    /// browser's find bar keeps it across a navigation.
    public func pageChanged() {
        resetForNewQuery()
    }

    /// Searches the page for the query and records the answer. `matches` is the web view's own find
    /// (nil when it failed), `count` runs `BrowserScripts.findCount`, and `clear` takes the
    /// highlights off for an empty query.
    public func search(matches: @MainActor (String) async -> Bool?, count: @MainActor (String) async -> Any?,
                       clear: @MainActor () -> Void, isClosed: @MainActor () -> Bool = { false }) async {
        let query = self.query
        guard !query.isEmpty else {
            resetForNewQuery()
            clear()
            return
        }
        let matched = await matches(query)
        guard self.query == query, !isClosed() else { return }
        guard let matched else {
            record(found: false, total: 0, current: nil)
            return
        }
        var total: Int?
        var current: Int?
        if let pair = await count(query) as? [NSNumber], pair.count == 2, pair[0].intValue > 0 {
            total = pair[0].intValue
            if pair[1].intValue > 0 { current = pair[1].intValue }
        }
        guard self.query == query else { return }
        record(found: matched, total: total, current: current)
    }

    /// What a finished search found. A `current` outside `1...total` is dropped, never shown.
    public func record(found: Bool, total: Int?, current: Int?) {
        searched = true
        self.found = found
        guard found, let total, total > 0 else {
            self.total = found ? nil : 0
            self.current = nil
            return
        }
        self.total = total
        self.current = current.flatMap { (1...total).contains($0) ? $0 : nil }
    }

    /// What the bar says beside the field: nothing for an empty query, "No matches", the match
    /// count, then "3 of 12" once the page's selection sits on a match.
    public var countText: String {
        guard !query.isEmpty, searched else { return "" }
        guard found else { return "No matches" }
        guard let total, total > 0 else { return "Found" }
        if let current { return "\(current) of \(total)" }
        return total == 1 ? "1 match" : "\(total) matches"
    }
}
