import Foundation
import Observation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI

// The Mac's Orchestrators: one conversation per lead, and a read-only Work inspector for its team. This model owns what the
// window remembers around the shared `OrchestratorClient` (scroll anchors, the pane's search and folds); the client owns
// the host's data. Nothing here starts an agent: a lead exists on the host after its first message.

@MainActor @Observable
final class OrchestratorsModel {
    let client: OrchestratorClient
    /// The host connection this model reads. A new connection builds a new model that carries this one's memory.
    @ObservationIgnored let host: RemoteHostClient
    /// The Work pane's width, dragged at its divider like a Project's pane.
    @ObservationIgnored let pane = RightPaneState(widthKey: "shepherd.orchestratorPaneWidth",
                                                  defaultWidth: SHLeadMetrics.paneWidth - AppLayout.dividerWidth)
    var paneOpen = true
    var query = ""
    /// Groups the person folded, session-only.
    var folded: Set<OrchestratorWork.Group.ID> = []
    /// A detached reader keeps a separate native bookmark for each conversation, including inspections.
    struct Conversation: Hashable {
        let lead: OrchestratorID
        let assignment: AssignmentID?
    }
    @ObservationIgnored private var bookmarks: [Conversation: ThreadBookmark] = [:]
    /// Unsent conversations aren't in the host's list yet. Keep their sidebar identities until accepted.
    private var drafts: [OrchestratorID] = []
    /// Each lead's composer attachments and capture, kept while another lead is open (its words live in the client's store).
    @ObservationIgnored private var inputs: [OrchestratorID: ThreadInput] = [:]
    @ObservationIgnored private var viewers = 0
    @ObservationIgnored private var pump: Task<Void, Never>?

    init(client: OrchestratorClient, host: RemoteHostClient, carrying old: OrchestratorsModel? = nil) {
        self.client = client
        self.host = host
        if let old {
            paneOpen = old.paneOpen
            query = old.query
            folded = old.folded
            bookmarks = old.bookmarks
            drafts = old.drafts
            // Do not let a late Send on the old connection remove attachments from the restored draft.
            inputs = old.inputs.mapValues { previous in
                let input = ThreadInput()
                input.attachments = previous.attachments
                input.capture = previous.capture
                return input
            }
            client.restoreSession(from: old.client)
        }
    }

    // MARK: Selection

    /// Opens a lead's conversation. The client keeps each lead's unsent text, the one copy a send that is accepted
    /// while another lead is open clears, so a message that was taken never comes back.
    func select(_ id: OrchestratorID) {
        guard client.selected != id else { return }
        rememberDraft()
        client.select(id)
        refreshSelection()
    }

    /// A blank conversation: nothing starts until the first message is sent.
    func newLead() {
        rememberDraft()
        client.newLead()
        refreshSelection()
    }

    /// Opens one assignment's work in the pane: the one inspector, whichever row or link asked.
    func inspect(_ id: AssignmentID) {
        paneOpen = true
        guard client.inspecting != id else { return }
        client.inspect(id)
        refreshSelection()
    }

    func closeInspection() {
        client.inspect(nil)
        refreshSelection()
    }

    func bookmark(for conversation: Conversation) -> ThreadBookmark {
        if let bookmark = bookmarks[conversation] { return bookmark }
        let bookmark = ThreadBookmark()
        bookmarks[conversation] = bookmark
        return bookmark
    }

    private func rememberDraft() {
        guard let lead = client.selected, !client.leads.contains(where: { $0.id == lead }) else { return }
        drafts.removeAll { $0 == lead }
        if hasDraft(lead) { drafts.insert(lead, at: 0) }
    }

    private func hasDraft(_ lead: OrchestratorID) -> Bool {
        client.composerStore(for: lead).hasDraft || inputs[lead]?.attachments.isEmpty == false || inputs[lead]?.capture != nil
    }

    func leadRows(showing: Bool) -> [OrchestratorLeadRow] {
        let listed = OrchestratorLeadRow.rows(leads: client.leads, selected: client.selected, showing: showing)
        let known = Set(listed.map(\.id))
        let unsent = drafts.compactMap { id -> OrchestratorLeadRow? in
            guard !known.contains(id), hasDraft(id) else { return nil }
            let text = client.composerStore(for: id).draft.trimmingCharacters(in: .whitespacesAndNewlines)
            return OrchestratorLeadRow(id: id, name: text.isEmpty ? OrchestratorLeadRow.blankName : String(text.prefix(60)),
                                       summary: "Draft", selected: false, isNew: true)
        }
        return listed.prefix(while: \.isNew) + unsent + listed.drop(while: \.isNew)
    }

    /// The lead's composer input (images, capture): one per lead, so a lead left and returned to keeps what was attached and
    /// another lead never sends it.
    func input(for lead: OrchestratorID) -> ThreadInput {
        if let input = inputs[lead] { return input }
        let input = ThreadInput()
        inputs[lead] = input
        return input
    }

    // MARK: Refresh while visible

    /// Sidebar and page share a bootstrap read. A live host pushes later changes, but opening a different
    /// conversation (or replacing the connection) needs a fresh page even when nothing changed on the host.
    func appear() {
        viewers += 1
        if viewers == 1 { refreshSelection() }
    }

    private func refreshSelection() {
        guard viewers > 0 else { return }
        pump?.cancel()
        pump = Task { [client] in
            while !Task.isCancelled {
                await client.refresh()
                if client.supportsLiveThreads { return }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    func disappear() {
        viewers = max(0, viewers - 1)
        guard viewers == 0 else { return }
        pump?.cancel()
        pump = nil
    }
}

// MARK: Sidebar rows

/// One lead's row in the sidebar.
struct OrchestratorLeadRow: Identifiable, Equatable {
    let id: OrchestratorID
    let name: String
    let summary: String?
    let selected: Bool
    /// A blank conversation the host doesn't know yet.
    let isNew: Bool

    static let blankName = "New Orchestrator"

    /// The newest lead first. A blank conversation the host doesn't list yet leads the list, selected.
    static func rows(leads: [OrchestratorSummary], selected: OrchestratorID?, showing: Bool) -> [OrchestratorLeadRow] {
        let listed = leads.enumerated().sorted { a, b in
            a.element.updatedAt != b.element.updatedAt ? a.element.updatedAt > b.element.updatedAt : a.offset < b.offset
        }.map { _, lead in
            OrchestratorLeadRow(id: lead.id, name: lead.name.isEmpty ? blankName : lead.name,
                                summary: lead.stopped ? "stopped" : lead.working > 0 ? "\(lead.working) working" : nil,
                                selected: showing && lead.id == selected, isNew: false)
        }
        guard let selected, !leads.contains(where: { $0.id == selected }) else { return listed }
        return [OrchestratorLeadRow(id: selected, name: blankName, summary: nil, selected: showing, isNew: true)] + listed
    }
}

// MARK: Work

/// The Work pane's list: the lead's assignments grouped by initiative, derived from one read of the team.
struct OrchestratorWork: Equatable {
    struct Row: Identifiable, Equatable {
        let id: AssignmentID
        let title: String
        let engineer: String
        let phase: OrchestratorAssignment.Phase
        let detail: String
        let model: String?
        let updatedAt: Date

        var phaseWord: String { OrchestratorWork.word(phase) }
        /// Stopping and unconfirmed work needs the person's eye: nothing proved it stopped.
        var needsAttention: Bool { phase == .failed || phase == .unknown || phase == .stopping }
        var isActive: Bool { OrchestratorWork.rank(phase) < 3 }
    }

    struct Group: Identifiable, Equatable {
        enum ID: Hashable { case initiative(InitiativeID), unassigned, status(OrchestratorWorkSection) }
        let id: ID
        let title: String
        let stopped: Bool
        let rows: [Row]
    }

    let groups: [Group]
    /// Assignments the lead has, before any search.
    let total: Int
    let working: Int
    let needsAttention: Int

    /// Conversation and team search keep initiative names; the inspector leads with what is happening now.
    var statusGroups: [Group] {
        let rows = Dictionary(grouping: groups.flatMap(\.rows)) { OrchestratorWorkSection($0.phase) }
        return OrchestratorWorkSection.allCases.compactMap { section in
            guard let matches = rows[section] else { return nil }
            return Group(id: .status(section), title: section.rawValue, stopped: false, rows: matches)
        }
    }

    static let unassignedTitle = "No initiative"

    init(_ result: OrchestratorResult?, query: String = "") {
        guard let result else {
            groups = []; total = 0; working = 0; needsAttention = 0
            return
        }
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let engineers = Dictionary(result.engineers.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let initiatives = Dictionary(result.initiatives.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let rows = result.assignments.map { assignment -> (assignment: OrchestratorAssignment, row: Row) in
            let engineer = engineers[assignment.engineerID]
            return (assignment, Row(id: assignment.id, title: assignment.title, engineer: engineer?.name ?? "Engineer",
                                    phase: assignment.phase, detail: assignment.detail, model: assignment.model, updatedAt: assignment.updatedAt))
        }
        func matches(_ item: (assignment: OrchestratorAssignment, row: Row)) -> Bool {
            guard !needle.isEmpty else { return true }
            let engineer = engineers[item.assignment.engineerID]
            let initiative = item.assignment.initiativeID.flatMap { initiatives[$0]?.title }
            return [item.row.title, item.row.engineer, engineer?.expertise, item.row.detail, initiative, item.row.phaseWord, item.row.model]
                .contains { $0?.lowercased().contains(needle) == true }
        }
        func ordered(_ items: [(assignment: OrchestratorAssignment, row: Row)]) -> [Row] {
            items.enumerated().sorted { a, b in
                let (ra, rb) = (OrchestratorWork.rank(a.element.row.phase), OrchestratorWork.rank(b.element.row.phase))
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

    var isEmpty: Bool { groups.allSatisfy(\.rows.isEmpty) }

    static func word(_ phase: OrchestratorAssignment.Phase) -> String {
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

// MARK: Transcript

/// The conversation's entries in the order read: oldest first, ties kept in the order the host gave.
enum OrchestratorTranscript {
    static func ordered(_ entries: [OrchestratorEntry]) -> [OrchestratorEntry] {
        entries.enumerated().sorted { a, b in
            a.element.date != b.element.date ? a.element.date < b.element.date : a.offset < b.offset
        }.map(\.element)
    }

    /// Whether the entry opens an assignment's work when pressed.
    static func opensWork(_ entry: OrchestratorEntry) -> Bool {
        entry.assignmentID != nil && [.progress, .evidence, .file, .usage, .failure, .engineer, .instruction].contains(entry.kind)
    }
}
