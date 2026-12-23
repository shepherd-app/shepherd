import Foundation
import ShepherdCore
import ShepherdProtocol

// What a lead's rows, its team's work and its work events say: one derivation from the host's read for the Mac's
// Orchestrators and the iPhone's and iPad's. The views both draw (a row, an event, each tone's color) are ShepherdSidebar's `OrchestratorWorkViews`.

/// How work stands, as a color. Amber is work a person should look at, failed work with it, or that hasn't started.
public enum OrchestratorTone: Equatable, Sendable {
    case working, attention, done, stopped

    public init(_ phase: OrchestratorAssignment.Phase) {
        switch phase {
        case .running, .reported: self = .working
        case .queued, .waiting, .stopping, .unknown, .failed: self = .attention
        case .verified: self = .done
        case .stopped: self = .stopped
        }
    }
}

/// One lead's row in the sidebar and the phone's list.
public struct OrchestratorLeadRow: Identifiable, Equatable, Sendable {
    public let id: OrchestratorID
    public let name: String
    public let summary: String?
    public let selected: Bool
    /// A blank conversation the host doesn't know yet.
    public let isNew: Bool

    public static let blankName = "New Orchestrator"

    public init(id: OrchestratorID, name: String, summary: String?, selected: Bool, isNew: Bool) {
        self.id = id
        self.name = name
        self.summary = summary
        self.selected = selected
        self.isNew = isNew
    }

    public init(_ lead: OrchestratorSummary, selected: Bool = false) {
        self.init(id: lead.id, name: Self.name(lead), summary: lead.stopped ? "stopped" : lead.working > 0 ? "\(lead.working) working" : nil,
                  selected: selected, isNew: false)
    }

    public static func name(_ lead: OrchestratorSummary?) -> String {
        guard let name = lead?.name.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return blankName }
        return name
    }

    /// The newest lead first, ties as the host listed them.
    public static func ordered(_ leads: [OrchestratorSummary]) -> [OrchestratorSummary] {
        leads.enumerated().sorted { a, b in
            a.element.updatedAt != b.element.updatedAt ? a.element.updatedAt > b.element.updatedAt : a.offset < b.offset
        }.map(\.element)
    }

    /// The leads in order. A blank conversation the host doesn't list yet leads the list, selected.
    public static func rows(leads: [OrchestratorSummary], selected: OrchestratorID?, showing: Bool) -> [OrchestratorLeadRow] {
        let listed = ordered(leads).map { OrchestratorLeadRow($0, selected: showing && $0.id == selected) }
        guard let selected, !leads.contains(where: { $0.id == selected }) else { return listed }
        return [OrchestratorLeadRow(id: selected, name: blankName, summary: nil, selected: showing, isNew: true)] + listed
    }
}

/// The Work list: the lead's assignments grouped by initiative, derived from one read of the team.
public struct OrchestratorWork: Equatable, Sendable {
    public struct Row: Identifiable, Equatable, Sendable {
        public let id: AssignmentID
        public let title: String
        public let engineer: String
        public let phase: OrchestratorAssignment.Phase
        public let detail: String
        public let model: String?
        public let updatedAt: Date

        init(_ assignment: OrchestratorAssignment, engineer: OrchestratorEngineer?) {
            id = assignment.id
            title = assignment.title
            self.engineer = engineer?.name ?? "Engineer"
            phase = assignment.phase
            detail = assignment.detail
            model = assignment.model
            updatedAt = assignment.updatedAt
        }

        public var phaseWord: String { OrchestratorWork.word(phase) }
        public var tone: OrchestratorTone { OrchestratorTone(phase) }
        /// Under the title: "Checking delayed deliveries · Kai", "Working · Kai" before the engineer says more.
        public var line: String { [detail.isEmpty ? phaseWord.capitalized : detail, engineer].joined(separator: " · ") }
        /// Over the assignment's own record: "Kai · working · Claude Opus 5". `names` gives the model its name; its id stands in for one unknown.
        public func heading(names: ModelNameLookup) -> String {
            [engineer, phaseWord, model.map { names.name(of: $0) ?? $0 }].compactMap { $0 }.joined(separator: " · ")
        }
        /// What a screen reader says: the state in words, which the dot shows in color.
        public var spoken: String { "\(title), \(engineer), \(phaseWord)" }
        /// Stopping and unconfirmed work needs the person's eye: nothing proved it stopped.
        public var needsAttention: Bool { phase == .failed || phase == .unknown || phase == .stopping }
    }

    public struct Group: Identifiable, Equatable, Sendable {
        public enum ID: Hashable, Sendable { case initiative(InitiativeID), unassigned, status(OrchestratorWorkSection) }
        public let id: ID
        public let title: String
        public let stopped: Bool
        public let rows: [Row]
    }

    public let groups: [Group]
    /// Assignments the lead has, before any search.
    public let total: Int
    public let working: Int
    public let needsAttention: Int

    /// Conversation and team search keep initiative names; the inspector leads with what is happening now.
    public var statusGroups: [Group] {
        let rows = Dictionary(grouping: groups.flatMap(\.rows)) { OrchestratorWorkSection($0.phase) }
        return OrchestratorWorkSection.allCases.compactMap { section in
            guard let matches = rows[section] else { return nil }
            return Group(id: .status(section), title: section.rawValue, stopped: false, rows: matches)
        }
    }

    public static let unassignedTitle = "No initiative"
    public static let searchPrompt = "Find work or an engineer"
    public static let noMatches = "No work matches."
    public static let empty = "Engineers the Orchestrator brings in show here, grouped by what they're working on."

    /// A search finds a model by its id and by its name in `names`.
    public init(_ result: OrchestratorResult?, query: String = "", names: ModelNameLookup = .none) {
        guard let result else {
            groups = []; total = 0; working = 0; needsAttention = 0
            return
        }
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let engineers = Dictionary(result.engineers.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let initiatives = Dictionary(result.initiatives.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        typealias Item = (assignment: OrchestratorAssignment, row: Row)
        let rows = result.assignments.map { assignment -> Item in (assignment, Row(assignment, engineer: engineers[assignment.engineerID])) }
        func matches(_ item: Item) -> Bool {
            guard !needle.isEmpty else { return true }
            let engineer = engineers[item.assignment.engineerID]
            let initiative = item.assignment.initiativeID.flatMap { initiatives[$0]?.title }
            return [item.row.title, item.row.engineer, engineer?.expertise, item.row.detail, initiative, item.row.phaseWord, item.row.model,
                    item.row.model.flatMap(names.name(of:))]
                .contains { $0?.lowercased().contains(needle) == true }
        }
        func ordered(_ items: [Item]) -> [Row] {
            items.enumerated().sorted { a, b in
                let (ra, rb) = (Self.rank(a.element.row.phase), Self.rank(b.element.row.phase))
                if ra != rb { return ra < rb }
                if a.element.assignment.updatedAt != b.element.assignment.updatedAt {
                    return a.element.assignment.updatedAt > b.element.assignment.updatedAt
                }
                return a.offset < b.offset
            }.map(\.element.row)
        }
        let shown = rows.filter(matches)
        var built: [Group] = []
        for initiative in result.initiatives {
            let own = shown.filter { $0.assignment.initiativeID == initiative.id }
            // An initiative with no work yet still shows (a stopped one says so), unless a search is narrowing.
            if own.isEmpty && !needle.isEmpty { continue }
            built.append(Group(id: .initiative(initiative.id), title: initiative.title, stopped: initiative.stopped, rows: ordered(own)))
        }
        // Work naming an initiative the read doesn't list sits with the unassigned rather than disappearing.
        let loose = shown.filter { item in item.assignment.initiativeID.map { initiatives[$0] == nil } ?? true }
        if !loose.isEmpty { built.append(Group(id: .unassigned, title: Self.unassignedTitle, stopped: false, rows: ordered(loose))) }
        groups = built
        total = rows.count
        working = rows.filter { $0.row.phase == .running }.count
        needsAttention = rows.filter(\.row.needsAttention).count
    }

    public var isEmpty: Bool { groups.allSatisfy(\.rows.isEmpty) }

    /// One assignment as its row says it, from the first read that lists it (an inspection, then the team).
    public static func row(_ id: AssignmentID?, in results: OrchestratorResult?...) -> Row? {
        let results = results.compactMap { $0 }
        guard let assignment = results.lazy.compactMap({ $0.assignments.first { $0.id == id } }).first else { return nil }
        return Row(assignment, engineer: results.lazy.compactMap { $0.engineers.first { $0.id == assignment.engineerID } }.first)
    }

    public static func word(_ phase: OrchestratorAssignment.Phase) -> String {
        switch phase {
        case .queued: "queued"
        case .waiting: "waiting"
        case .running: "working"
        case .reported: "reported"
        case .verified: "verified"
        case .failed: "failed"
        case .stopping: "stopping"
        case .stopped: "stopped"
        case .unknown: "unconfirmed"
        }
    }

    /// Live work first, then what failed, then what finished.
    static func rank(_ phase: OrchestratorAssignment.Phase) -> Int {
        switch phase {
        case .running, .stopping, .unknown: 0
        case .waiting, .queued: 1
        case .failed: 2
        case .reported: 3
        case .verified: 4
        case .stopped: 5
        }
    }
}

/// A work event in the lead's conversation: what it says and whether it opens the work.
public enum OrchestratorEvent {
    /// "Rowan failed", "Evidence from Rowan", "Rowan"; nil where only the event's own words are known.
    public static func label(_ entry: OrchestratorEntry, in work: OrchestratorResult?) -> String? {
        let engineerID = work?.assignments.first { $0.id == entry.assignmentID }?.engineerID
        let engineer = work?.engineers.first { $0.id == engineerID }?.name
        return switch entry.kind {
        case .failure: engineer.map { "\($0) failed" } ?? "Failed"
        case .evidence, .file: engineer.map { "Evidence from \($0)" } ?? "Evidence"
        default: engineer
        }
    }

    /// Whether the entry opens an assignment's work when pressed.
    public static func opensWork(_ entry: OrchestratorEntry) -> Bool {
        entry.assignmentID != nil && [.progress, .evidence, .file, .usage, .failure, .engineer, .instruction].contains(entry.kind)
    }
}

/// The words around a lead's conversation.
public enum OrchestratorWords {
    public static let placeholder = "Message the Orchestrator"
    public static let blankMessage = "Say what you want done. The lead answers, or brings in engineers and reports back here."
    public static let unreachable = "Couldn't reach the Orchestrator"
    public static let filesTitle = "Recent edits and writes"
    public static let usageTitle = "Recent model calls · tokens"
    public static let noFiles = "No file edits recorded."
    public static let noUsage = "No token counts reported."
}
