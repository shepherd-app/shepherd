import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// What the Orchestrator screens show, derived from the host's read: pure values, no views, so the grouping and wording
/// are checked without a simulator (`OrchestratorPresentationCheck`).
enum OrchestratorTone: Equatable, Sendable {
    case working, waiting, done, failed, stopped, idle
}

struct OrchestratorWorkRow: Identifiable, Equatable {
    let id: AssignmentID
    let engineer: String
    let title: String
    let phase: OrchestratorAssignment.Phase
    let detail: String
    let model: String?

    var tone: OrchestratorTone { OrchestratorPresentation.tone(phase) }
    var status: String { OrchestratorPresentation.phaseLabel(phase) }
    /// "Rowan · Working" over the title; the detail and model follow when the host said them.
    var line: String { [engineer, status, model].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ") }
}

struct OrchestratorWorkGroup: Identifiable, Equatable {
    /// nil is work with no initiative, which is first-class.
    let initiative: InitiativeID?
    let title: String
    let stopped: Bool
    let rows: [OrchestratorWorkRow]
    var id: String { initiative?.rawValue ?? "" }
}

/// One line of the lead's conversation.
struct OrchestratorLine: Identifiable, Equatable {
    let id: UUID
    let kind: OrchestratorEntry.Kind
    let text: String
    /// The engineer who said or produced it, when its assignment is known.
    let engineer: String?
    /// Where its evidence opens, for a line that is about one assignment's work.
    let assignment: AssignmentID?
    /// How many images the message carried, as the host recorded it (never the images themselves).
    var images: Int? = nil

    /// Whether the line is the person's own words.
    var fromPerson: Bool { kind == .person }
    /// Whether it opens an assignment's actual record (read-only).
    var opensEvidence: Bool { assignment != nil && Self.openable.contains(kind) }

    private static let openable: Set<OrchestratorEntry.Kind> = [.progress, .evidence, .engineer, .file, .usage, .failure]
}

enum OrchestratorPresentation {
    typealias Section = OrchestratorWorkSection

    static func sections(_ groups: [OrchestratorWorkGroup]) -> [Section: [OrchestratorWorkRow]] {
        Dictionary(grouping: groups.flatMap(\.rows)) { Section($0.phase) }
    }

    static func phaseLabel(_ phase: OrchestratorAssignment.Phase) -> String {
        switch phase {
        case .queued: "Queued"
        case .waiting: "Waiting"
        case .running: "Working"
        case .reported: "Reported"
        case .verified: "Verified"
        case .failed: "Failed"
        case .stopping: "Stopping"
        case .stopped: "Stopped"
        case .unknown: "Unconfirmed"
        }
    }

    static func tone(_ phase: OrchestratorAssignment.Phase) -> OrchestratorTone {
        switch phase {
        case .running, .stopping, .unknown: .working
        case .queued, .waiting: .waiting
        case .reported: .working
        case .verified: .done
        case .failed: .failed
        case .stopped: .stopped
        }
    }

    /// Live work first, then what failed, then what finished, then what was stopped.
    private static func rank(_ phase: OrchestratorAssignment.Phase) -> Int {
        switch phase {
        case .running, .stopping, .unknown: 0
        case .waiting, .queued: 1
        case .failed: 2
        case .reported, .verified: 3
        case .stopped: 4
        }
    }

    /// The row's second line in a list of leads: "3 working", "Stopped", or nothing for a quiet lead.
    static func summary(_ lead: OrchestratorSummary) -> String? {
        if lead.stopped { return "Stopped" }
        return lead.working > 0 ? "\(lead.working) working" : nil
    }

    static func name(_ lead: OrchestratorSummary?) -> String {
        guard let name = lead?.name.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return "New Orchestrator" }
        return name
    }

    /// The assignments grouped by initiative, in the order the host listed the initiatives; work with none last.
    static func groups(_ result: OrchestratorResult?, query: String = "", names: ModelNameLookup = .none) -> [OrchestratorWorkGroup] {
        guard let result else { return [] }
        let engineers = Dictionary(result.engineers.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        func row(_ assignment: OrchestratorAssignment) -> OrchestratorWorkRow {
            .init(id: assignment.id, engineer: engineers[assignment.engineerID] ?? "Engineer", title: assignment.title,
                  phase: assignment.phase, detail: assignment.detail, model: assignment.model.map { names.name(of: $0) ?? $0 })
        }
        func ordered(_ assignments: [OrchestratorAssignment]) -> [OrchestratorWorkRow] {
            assignments.enumerated()
                .sorted { a, b in
                    let (x, y) = (rank(a.element.phase), rank(b.element.phase))
                    if x != y { return x < y }
                    if a.element.updatedAt != b.element.updatedAt { return a.element.updatedAt > b.element.updatedAt }
                    return a.offset < b.offset
                }
                .map { row($0.element) }
        }
        var groups: [OrchestratorWorkGroup] = []
        for initiative in result.initiatives {
            let members = result.assignments.filter { $0.initiativeID == initiative.id }
            if members.isEmpty { continue }
            groups.append(.init(initiative: initiative.id, title: initiative.title, stopped: initiative.stopped, rows: ordered(members)))
        }
        let known = Set(result.initiatives.map(\.id))
        // An assignment whose initiative the host did not list is still work: it sits with the unorganized.
        let loose = result.assignments.filter { $0.initiativeID.map { !known.contains($0) } ?? true }
        if !loose.isEmpty { groups.append(.init(initiative: nil, title: groups.isEmpty ? "Work" : "Other work", stopped: false, rows: ordered(loose))) }
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return groups }
        return groups.compactMap { group in
            if group.title.localizedStandardContains(term) { return group }
            let matches = group.rows.filter { $0.title.localizedStandardContains(term) || $0.line.localizedStandardContains(term) }
            guard !matches.isEmpty else { return nil }
            return OrchestratorWorkGroup(initiative: group.initiative, title: group.title, stopped: group.stopped, rows: matches)
        }
    }

    /// Each custom Work message contributes one note, in message order. Associate it by identity, not
    /// wording: two engineers can report identical progress in the same turn.
    static func noteEntries(in row: NativeThreadRow) -> [String: UUID] {
        guard let items = row.presentation?.items else { return [:] }
        let notes = items.compactMap { item -> String? in
            if case .note(let id, _) = item { return id }
            return nil
        }
        guard !notes.isEmpty else { return [:] }
        let entries = row.turn.messages.filter { $0.role == "custom" }.map(\.entryID)
        guard notes.count == entries.count else { return [:] }
        var ids: [String: UUID] = [:]
        for (note, entry) in zip(notes, entries) { ids[note] = UUID(uuidString: entry) }
        return ids
    }

    /// The conversation oldest first, so the newest sits above the composer; ties keep the host's order.
    static func lines(_ result: OrchestratorResult?) -> [OrchestratorLine] {
        guard let result else { return [] }
        let engineers = Dictionary(result.engineers.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let assigned = Dictionary(result.assignments.map { ($0.id, $0.engineerID) }, uniquingKeysWith: { first, _ in first })
        return result.entries.enumerated()
            .sorted { a, b in a.element.date != b.element.date ? a.element.date < b.element.date : a.offset < b.offset }
            .map { _, entry in
                let engineer = entry.assignmentID.flatMap { assigned[$0] }.flatMap { engineers[$0] }
                return OrchestratorLine(id: entry.id, kind: entry.kind, text: entry.messageText, engineer: engineer, assignment: entry.assignmentID,
                                        images: entry.imageCount)
            }
    }

    /// An assignment's own record: its entries, read in the lead's context so engineers keep their names.
    static func evidence(_ inspection: OrchestratorResult?, context: OrchestratorResult?) -> [OrchestratorLine] {
        guard let inspection else { return [] }
        var merged = inspection
        if let context {
            if merged.engineers.isEmpty { merged.engineers = context.engineers }
            if merged.assignments.isEmpty { merged.assignments = context.assignments }
        }
        return lines(merged)
    }

    /// The assignment being inspected, as the inspector heads it.
    static func assignment(_ id: AssignmentID?, in result: OrchestratorResult?) -> OrchestratorWorkRow? {
        guard let id else { return nil }
        return groups(result).flatMap(\.rows).first { $0.id == id }
    }

    /// A disconnected lead can stay visible, but an empty Projects list is not proof of Orchestrator support.
    static func replacesProjects(serving: Bool, hasSession: Bool, projectsServing: Bool, hasProjects: Bool) -> Bool {
        serving || (hasSession && !projectsServing && !hasProjects)
    }

    /// What stands where Projects were: Orchestrators while a host serves them, an older host's Projects, or nothing. A host that
    /// offers the Orchestrators switch never serves legacy Projects. No host is not evidence of a legacy host.
    enum ProjectsEntry: Equatable { case orchestrators, projects, none }

    static func entry(serving: Bool, hasSession: Bool, projectsServing: Bool, hasProjects: Bool) -> ProjectsEntry {
        if replacesProjects(serving: serving, hasSession: hasSession, projectsServing: projectsServing, hasProjects: hasProjects) {
            return .orchestrators
        }
        return projectsServing || hasProjects ? .projects : .none
    }
}
