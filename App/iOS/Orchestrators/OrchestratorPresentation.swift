import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// What only the iPhone and iPad derive of Orchestrators: which notes of a turn are work events, and what stands where Projects
/// were. Work, leads and events say what the Mac says (`OrchestratorWork`, `OrchestratorLeadRow`, `OrchestratorEvent`).
enum OrchestratorPresentation {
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
