import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// One row in the command palette: a destination or an action.
struct PaletteItem: Identifiable, Equatable {
    enum Kind: Equatable {
        case agent(AgentID)
        case space(SpaceID)
        case child(agentID: AgentID, child: ChildRun)
        case remoteAgent(hostID: UUID, agentID: AgentID)
        case remoteSpace(hostID: UUID)
        case remoteChild(hostID: UUID, agentID: AgentID, child: ChildRun)
        case remoteOperation(hostID: UUID, agentID: AgentID)
        /// A Project, on this Mac or a connected host: its page.
        case project(LogicalProjectRef)
        /// A file in a thread's folder (absolute, under the Files tab's root): the Files tab on it.
        case file(agentID: AgentID, path: String)
        case action(String)

        // Child progress is not palette presentation. Labels/durations/chords are compared by
        // PaletteItem; the kind adds only activation identity and the rendered status color.
        // Activation resolves the current run, never this potentially older snapshot.
        static func == (lhs: Self, rhs: Self) -> Bool {
            switch (lhs, rhs) {
            case let (.agent(a), .agent(b)): a == b
            case let (.space(a), .space(b)): a == b
            case let (.child(a, x), .child(b, y)):
                a == b && x.runID == y.runID && x.childIndex == y.childIndex && nativeSubagentState(x) == nativeSubagentState(y)
            case let (.remoteAgent(ah, a), .remoteAgent(bh, b)): ah == bh && a == b
            case let (.remoteSpace(a), .remoteSpace(b)): a == b
            case let (.remoteChild(ah, a, x), .remoteChild(bh, b, y)):
                ah == bh && a == b && x.runID == y.runID && x.childIndex == y.childIndex && nativeSubagentState(x) == nativeSubagentState(y)
            case let (.remoteOperation(ah, a), .remoteOperation(bh, b)): ah == bh && a == b
            case let (.project(a), .project(b)): a == b
            case let (.file(a, x), .file(b, y)): a == b && x == y
            case let (.action(a), .action(b)): a == b
            default: false
            }
        }
    }

    /// Grouping header in the results list, in display order.
    enum Section: Int, CaseIterable {
        case commands, thisThread, subagents, agents, projects, spaces, files, conversations

        var title: String {
            switch self {
            case .commands: "Commands"
            case .thisThread: "This thread"
            case .subagents: "Subagents"
            case .agents: "Agents"
            case .projects: "Projects"
            case .spaces: "Spaces"
            case .files: "Files"
            case .conversations: "Found in conversations"
            }
        }

        /// Destinations stay out of the idle list (it would be the whole sidebar again); they
        /// appear once there is a query or the Agents scope is chosen.
        var isDestination: Bool {
            switch self {
            case .agents, .projects, .spaces, .files, .conversations: true
            case .commands, .thisThread, .subagents: false
            }
        }
    }

    /// The scope pills beside the search field. Go to (⌘P) is where to go, never what to do:
    /// threads, Projects, Spaces, and the files of the thread on screen.
    enum Scope: CaseIterable {
        case all, commands, agents, goTo

        var title: String {
            switch self {
            case .all: "All"
            case .commands: "Commands"
            case .agents: "Agents"
            case .goTo: "Go to"
            }
        }

        func includes(_ section: Section) -> Bool {
            switch self {
            case .all: true
            case .commands: section == .commands || section == .thisThread
            case .agents: [.subagents, .agents, .spaces, .conversations].contains(section)
            case .goTo: [.agents, .projects, .spaces, .files].contains(section)
            }
        }
    }

    let id: String
    let kind: Kind
    let section: Section
    /// Row label ("New agent", "Rename", an agent's name).
    let title: String
    /// Dim trailing context ("in Shepherd/", "working tree", "proj · running").
    var subtitle: String?
    /// The real chord, as the keybinding store displays it ("⇧⌘N").
    var shortcut: String?
    /// SF Symbol for the 15pt row icon.
    var icon: String = "circle"
    /// Set on agent rows whose *session content* matched the query (the title may not
    /// contain it); shows a dim `…matched text…` snippet.
    var contentSnippet: String?

    /// Results can outlive a progress update. Resolve activation from the owning parent's
    /// current runs, including its newest payload; a removed run is no longer actionable.
    func currentChild(in runs: [ChildRun]) -> ChildRun? {
        switch kind {
        case .child(_, let child), .remoteChild(_, _, let child):
            runs.first { $0.runID == child.runID && $0.childIndex == child.childIndex }
        default: nil
        }
    }
}

/// Pure matching/ordering so palette behavior is testable without views.
enum PaletteSearch {
    /// Case-insensitive subsequence match ("nal" hits "new agent in ../").
    /// Returns a rank (lower is better) or nil for no match: word-prefix
    /// beats substring beats scattered subsequence.
    static func rank(query: String, in title: String) -> Int? {
        let q = query.lowercased()
        let t = title.lowercased()
        if q.isEmpty { return 0 }
        if t.hasPrefix(q) { return 0 }
        if t.split(separator: " ").contains(where: { $0.hasPrefix(q) }) { return 1 }
        if t.contains(q) { return 2 }
        // Scattered subsequence.
        var index = t.startIndex
        for ch in q {
            guard let found = t[index...].firstIndex(of: ch) else { return nil }
            index = t.index(after: found)
        }
        return 3
    }

    /// The rows for `scope` and `query`, grouped into sections; ranking orders rows within a
    /// section but sections keep their fixed order. An empty query in the All scope lists
    /// only commands, this thread, and subagents.
    static func filter(_ items: [PaletteItem], query: String, scope: PaletteItem.Scope = .all) -> [PaletteItem] {
        filter(items, query: query, scope: scope, probe: nil)
    }

    static func filter(_ items: [PaletteItem], query: String, scope: PaletteItem.Scope = .all,
                       probe: PaletteDerivationProbe?) -> [PaletteItem] {
        #if DEBUG
        probe?.searches += 1
        #endif
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        let scoped = items.filter { scope.includes($0.section) }
        guard !trimmed.isEmpty else {
            return capFiles(scope == .all ? scoped.filter { !$0.section.isDestination } : scoped)
        }
        var ranked: [(item: PaletteItem, rank: Int)] = []
        for item in scoped {
            #if DEBUG
            probe?.rankedItems += 1
            #endif
            let text = [item.title, item.subtitle].compactMap { $0 }.joined(separator: " ")
            if let r = rank(query: trimmed, in: item.title) ?? rank(query: trimmed, in: text).map({ $0 + 4 }) {
                ranked.append((item, r))
            }
        }
        ranked.sort { a, b in
            if a.item.section.rawValue != b.item.section.rawValue {
                return a.item.section.rawValue < b.item.section.rawValue
            }
            return a.rank < b.rank
        }
        return capFiles(ranked.map(\.item))
    }

    /// The most file rows one list shows: a folder can hold thousands, and a short query matches
    /// most of them. The best-ranked come first, so the cap keeps those.
    static let fileRowLimit = 50

    private static func capFiles(_ rows: [PaletteItem]) -> [PaletteItem] {
        var files = 0
        return rows.filter { row in
            guard row.section == .files else { return true }
            files += 1
            return files <= fileRowLimit
        }
    }
}

/// A thread and its folder, whose files Go to lists.
struct PaletteFilesRoot: Hashable {
    var agentID: AgentID
    var path: String
}

/// The files Go to lists for a thread's folder, read off the main thread: regular files under
/// it, hidden entries and `node_modules` skipped, at most `limit` of them so a large tree stays
/// quick to read and to rank. Absolute paths, under `root` as the Files tab spells it.
enum PaletteFiles {
    static let limit = 5_000

    static func list(root: String, limit: Int = limit) -> [String] {
        guard let walk = FileManager.default.enumerator(atPath: root) else { return [] }
        var paths: [String] = []
        while let relative = walk.nextObject() as? String, paths.count < limit, !Task.isCancelled {
            let name = (relative as NSString).lastPathComponent
            let type = walk.fileAttributes?[.type] as? FileAttributeType
            if type == .typeDirectory {
                if name.hasPrefix(".") || name == "node_modules" { walk.skipDescendants() }
                continue
            }
            guard type == .typeRegular, !name.hasPrefix(".") else { continue }
            paths.append((root as NSString).appendingPathComponent(relative))
        }
        return paths
    }
}
