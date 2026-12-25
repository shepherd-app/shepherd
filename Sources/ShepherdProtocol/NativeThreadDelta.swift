import Foundation
import ShepherdCore

/// One poll of a thread by a client that keeps the page it is answered (`RemoteRequest.nativeThreadPull`,
/// `RemoteProtocol.nativeThreadDeltaCapability`). It asks what `NativeThreadRequest.snapshot(expectedSessionID:afterRevision:)`
/// asks, and is answered the same, or with a `NativeThreadDelta` against the page it names.
public struct NativeThreadPull: Codable, Hashable, Sendable {
    public var piSessionID: String
    /// What the client shows: the host answers `unchanged` while this is still its revision.
    public var revision: UInt64
    /// The request on this connection whose answer the client holds whole, as the host sent it. nil when it holds none. The
    /// host compares with the page it sent for exactly that request, so an answer the client dropped is never built on.
    public var held: Int?

    public init(piSessionID: String, revision: UInt64, held: Int? = nil) {
        self.piSessionID = piSessionID
        self.revision = revision
        self.held = held
    }
}

/// The difference between two snapshots of one thread: `applied(to:)` the older rebuilds the newer whole.
///
/// It is taken from the two snapshots themselves, never from what the host believes it changed, so an edited, removed or
/// reordered row cannot be missed. A snapshot field this file doesn't name travels in `shell`: a new one costs bytes until it
/// is added to `fields`, never correctness.
///
/// A name added to `fields` must not be sent to a client that doesn't know it, so that needs a new capability.
public struct NativeThreadDelta: Codable, Hashable, Sendable {
    /// The newer snapshot without its rows, and without the values `same` names.
    public var shell: NativeThreadSnapshot
    /// The fields the newer snapshot takes from the held one.
    public var same: [String]
    public var messages: [Run]
    public var provisional: [Run]

    /// Consecutive rows of a list. `from` counts the held snapshot's rows, its `messages` and then its `provisional`, so a live
    /// row that became history is found too.
    public enum Run: Codable, Hashable, Sendable {
        /// Rows the client holds.
        case kept(from: Int, count: Int)
        /// A held row that changed: `row` whole, but each block `appends` lists carries only the text that follows the held
        /// block's.
        case grown(from: Int, row: NativeThreadMessage, appends: [Int])
        case sent(rows: [NativeThreadMessage])
    }

    /// nil when a whole page is the better answer: another session or generation, or most of the page would travel anyway.
    public init?(from held: NativeThreadSnapshot, to snapshot: NativeThreadSnapshot) {
        guard held.piSessionID == snapshot.piSessionID, held.generation == snapshot.generation else { return nil }
        var rows = RowDiff(held)
        messages = rows.runs(snapshot.messages, from: 0)
        provisional = rows.runs(snapshot.provisional, from: held.messages.count)
        guard rows.sentBytes * 2 <= rows.pageBytes else { return nil }
        shell = snapshot
        shell.messages = []
        shell.provisional = []
        same = []
        for field in Self.fields where field.isSame(held, snapshot) {
            field.clear(&shell)
            same.append(field.name)
        }
    }

    /// The newer snapshot, or nil when `held` is not the one this was taken from.
    public func applied(to held: NativeThreadSnapshot) -> NativeThreadSnapshot? {
        guard held.piSessionID == shell.piSessionID, held.generation == shell.generation,
              let messages = Self.rows(messages, of: held), let provisional = Self.rows(provisional, of: held) else { return nil }
        var value = shell
        for name in same {
            guard let field = Self.fields.first(where: { $0.name == name }) else { return nil }
            field.take(&value, held)
        }
        value.messages = messages
        value.provisional = provisional
        return value
    }

    private static func rows(_ runs: [Run], of held: NativeThreadSnapshot) -> [NativeThreadMessage]? {
        let messages = held.messages.count, total = messages + held.provisional.count
        func row(_ index: Int) -> NativeThreadMessage {
            index < messages ? held.messages[index] : held.provisional[index - messages]
        }
        var rows: [NativeThreadMessage] = []
        for run in runs {
            switch run {
            case .kept(let from, let count):
                guard from >= 0, count >= 0, from <= total, count <= total - from else { return nil }
                for index in from..<(from + count) { rows.append(row(index)) }
            case .grown(let from, var grown, let appends):
                guard (0..<total).contains(from) else { return nil }
                let old = row(from).blocks
                for block in appends {
                    guard old.indices.contains(block), grown.blocks.indices.contains(block) else { return nil }
                    grown.blocks[block].text = old[block].text + grown.blocks[block].text
                }
                rows.append(grown)
            case .sent(let sent):
                rows += sent
            }
        }
        return rows
    }

    // MARK: - Fields

    /// A field worth leaving out while it doesn't change: the ones that can be more than a few bytes.
    private struct Field: @unchecked Sendable {
        let name: String
        /// Unchanged, and with something to leave out.
        let isSame: (NativeThreadSnapshot, NativeThreadSnapshot) -> Bool
        let clear: (inout NativeThreadSnapshot) -> Void
        let take: (inout NativeThreadSnapshot, NativeThreadSnapshot) -> Void

        init<Value: Equatable>(_ name: String, _ path: WritableKeyPath<NativeThreadSnapshot, Value>, empty: Value) {
            self.name = name
            isSame = { $1[keyPath: path] != empty && $0[keyPath: path] == $1[keyPath: path] }
            clear = { $0[keyPath: path] = empty }
            take = { $0[keyPath: path] = $1[keyPath: path] }
        }
    }

    private static let fields: [Field] = [
        Field("supportedActions", \.supportedActions, empty: []),
        Field("thinkingLevels", \.thinkingLevels, empty: nil),
        Field("serviceTiers", \.serviceTiers, empty: nil),
        Field("dialogs", \.dialogs, empty: []),
        Field("widgets", \.widgets, empty: nil),
        Field("stats", \.stats, empty: nil),
        Field("commands", \.commands, empty: nil),
        Field("subagents", \.subagents, empty: nil),
        Field("queue", \.queue, empty: nil),
        Field("context", \.context, empty: nil),
        Field("turnChanges", \.turnChanges, empty: nil),
        Field("checkpointRecovery", \.checkpointRecovery, empty: nil),
        Field("goal", \.goal, empty: nil),
        Field("backgroundTasks", \.backgroundTasks, empty: nil),
    ]
}

/// Finds each row of a newer list among a held snapshot's.
private struct RowDiff {
    /// What a row and a page weigh beside their text, roughly: only for telling whether a delta is worth sending.
    static let rowBytes = 200, shellBytes = 2048

    let held: NativeThreadSnapshot
    private(set) var pageBytes = RowDiff.shellBytes
    private(set) var sentBytes = 0
    /// Where each held row is, made for the first row that is not where the one before it says.
    private var places: [String: Int]?

    init(_ held: NativeThreadSnapshot) { self.held = held }

    private var count: Int { held.messages.count + held.provisional.count }

    private subscript(index: Int) -> NativeThreadMessage {
        index < held.messages.count ? held.messages[index] : held.provisional[index - held.messages.count]
    }

    mutating func runs(_ rows: [NativeThreadMessage], from start: Int) -> [NativeThreadDelta.Run] {
        var runs: [NativeThreadDelta.Run] = []
        var sent: [NativeThreadMessage] = []
        var next = start
        func flush() {
            if !sent.isEmpty { runs.append(.sent(rows: sent)); sent = [] }
        }
        for row in rows {
            pageBytes += Self.bytes(row)
            if let index = place(of: row.entryID, near: next) {
                next = index + 1
                let old = self[index]
                if old == row {
                    flush()
                    if case .kept(let from, let count)? = runs.last, from + count == index {
                        runs[runs.count - 1] = .kept(from: from, count: count + 1)
                    } else {
                        runs.append(.kept(from: index, count: 1))
                    }
                    continue
                }
                if let (grown, appends) = Self.growth(of: old, into: row) {
                    flush()
                    sentBytes += Self.bytes(grown)
                    runs.append(.grown(from: index, row: grown, appends: appends))
                    continue
                }
            }
            sentBytes += Self.bytes(row)
            sent.append(row)
        }
        flush()
        return runs
    }

    private mutating func place(of id: String, near next: Int) -> Int? {
        if next < count, self[next].entryID == id { return next }
        if places == nil {
            places = Dictionary((0..<count).map { (self[$0].entryID, $0) }, uniquingKeysWith: { first, _ in first })
        }
        return places?[id]
    }

    private static func bytes(_ row: NativeThreadMessage) -> Int {
        row.blocks.reduce(rowBytes + (row.argumentsText?.utf8.count ?? 0)) { $0 + $1.text.utf8.count }
    }

    /// `new` with only the added text of every block that begins with `old`'s, and those blocks; nil when none does.
    private static func growth(of old: NativeThreadMessage, into new: NativeThreadMessage) -> (NativeThreadMessage, [Int])? {
        var grown = new
        var appends: [Int] = []
        for index in old.blocks.indices where index < new.blocks.count {
            guard let added = added(to: old.blocks[index].text, in: new.blocks[index].text) else { continue }
            grown.blocks[index].text = added
            appends.append(index)
        }
        return appends.isEmpty ? nil : (grown, appends)
    }

    /// What follows `old` in `new`, when `new` begins with exactly its bytes (`hasPrefix` and `==` take canonically equal text
    /// for the same). `old` is valid UTF-8, so the cut is never inside a scalar; it may be inside a character (a combining mark
    /// or the "\n" of a CRLF that came later), which joining the two bytes for bytes puts back.
    private static func added(to old: String, in new: String) -> String? {
        var old = old, new = new
        let length = old.utf8.count
        guard length > 0, new.utf8.count >= length else { return nil }
        return new.withUTF8 { new in
            old.withUTF8 { old in
                guard memcmp(old.baseAddress!, new.baseAddress!, length) == 0 else { return nil }
                return String(decoding: UnsafeBufferPointer(rebasing: new[length...]), as: UTF8.self)
            }
        }
    }
}

/// The pages one end of a connection keeps, so that a later answer can be only what changed: the host the last page it sent for
/// each thread, the client the last it was sent, both by the id of the request it answered. Whatever is missing here only costs
/// a whole page. A page's rows share their storage with the thread they came from while it still holds them.
public struct NativeThreadPages: Sendable {
    /// The threads a connection is kept a page of. The one pulled longest ago makes room.
    public static let limit = 8

    public struct Page: Sendable {
        public let agentID: AgentID
        public let id: Int
        public let snapshot: NativeThreadSnapshot
    }

    public private(set) var pages: [Page] = []

    public init() {}

    public subscript(agentID: AgentID) -> Page? { pages.first { $0.agentID == agentID } }

    /// Answers can come out of order; both ends keep the one to the later request.
    public mutating func keep(_ snapshot: NativeThreadSnapshot, of agentID: AgentID, answering id: Int) {
        if let page = self[agentID], page.id > id { return }
        release(agentID)
        pages.append(Page(agentID: agentID, id: id, snapshot: snapshot))
        if pages.count > Self.limit { pages.removeFirst(pages.count - Self.limit) }
    }

    public mutating func release(_ agentID: AgentID) { pages.removeAll { $0.agentID == agentID } }
    public mutating func release(where gone: (AgentID) -> Bool) { pages.removeAll { gone($0.agentID) } }
    public mutating func releaseAll() { pages = [] }
}
