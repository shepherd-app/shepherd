import Foundation
import ShepherdCore
import ShepherdProtocol

@main
struct OrchestratorPresentationCheck {
    static func main() {
        let space = SpaceID()
        let rowan = OrchestratorEngineer(name: "Rowan", expertise: "Notifications")
        let mira = OrchestratorEngineer(name: "Mira", expertise: "Verification")
        let release = OrchestratorInitiative(title: "Delay fix")
        let stopped = OrchestratorInitiative(title: "Cleanup", stopped: true)
        let empty = OrchestratorInitiative(title: "Nothing yet")
        let now = Date(timeIntervalSince1970: 1_000)
        func assignment(_ title: String, _ engineer: OrchestratorEngineer, _ initiative: OrchestratorInitiative?,
                        _ phase: OrchestratorAssignment.Phase, at seconds: Double) -> OrchestratorAssignment {
            OrchestratorAssignment(engineerID: engineer.id, initiativeID: initiative?.id, spaceID: space, title: title,
                                   phase: phase, updatedAt: now.addingTimeInterval(seconds))
        }
        let replay = assignment("Replay the eleven-second case", rowan, release, .reported, at: 1)
        let verify = assignment("Verify the fix", mira, release, .running, at: 2)
        let failed = assignment("Check the old build", mira, release, .failed, at: 3)
        let tidy = assignment("Remove the flag", rowan, stopped, .stopped, at: 4)
        let loose = assignment("Look at the logs", rowan, nil, .waiting, at: 5)
        let orphan = OrchestratorAssignment(engineerID: rowan.id, initiativeID: InitiativeID(), spaceID: space, title: "Lost", phase: .queued, updatedAt: now)
        let result = OrchestratorResult(
            engineers: [rowan, mira], initiatives: [release, stopped, empty],
            assignments: [replay, verify, failed, tidy, loose, orphan],
            entries: [
                OrchestratorEntry(kind: .lead, text: "Found it.", date: now.addingTimeInterval(20)),
                OrchestratorEntry(kind: .person, text: "Why was two seconds rejected?", date: now.addingTimeInterval(10)),
                OrchestratorEntry(kind: .evidence, text: "Replay: eleven seconds", assignmentID: replay.id, date: now.addingTimeInterval(30)),
                OrchestratorEntry(kind: .progress, text: "No assignment", date: now.addingTimeInterval(30)),
            ])

        let groups = OrchestratorPresentation.groups(result)
        precondition(groups.map(\.title) == ["Delay fix", "Cleanup", "Other work"],
                     "Initiatives keep the host's order, empty ones are left out, loose work is last")
        precondition(groups[0].rows.map(\.title) == ["Verify the fix", "Check the old build", "Replay the eleven-second case"],
                     "Live work first, then failures, then what finished")
        precondition(groups[1].stopped && !groups[0].stopped)
        precondition(groups[2].rows.map(\.title) == ["Look at the logs", "Lost"], "An unlisted initiative's work is still work")
        precondition(groups[0].rows[0].line == "Mira · Working", "A row names who has it and where it stands")
        precondition(OrchestratorPresentation.groups(nil).isEmpty)
        let byStatus = OrchestratorPresentation.sections(groups)
        precondition(byStatus[.active]?.map(\.id) == [verify.id, replay.id])
        precondition(byStatus[.waiting]?.map(\.id) == [loose.id, orphan.id])
        precondition(byStatus[.attention]?.map(\.id) == [failed.id])
        precondition(OrchestratorPresentation.Section(.unknown) == .attention)
        precondition(byStatus[.completed]?.map(\.id) == [tidy.id])
        let search = OrchestratorPresentation.groups(result, query: "  miRA  ").flatMap(\.rows)
        precondition(!search.isEmpty && search.allSatisfy { $0.engineer == "Mira" })
        precondition(OrchestratorPresentation.groups(result, query: "Delay fix") == [groups[0]])
        precondition(OrchestratorPresentation.groups(OrchestratorResult(assignments: [loose])).first?.title == "Work",
                     "Work with no initiative alone is just Work")
        precondition(OrchestratorPresentation.tone(.unknown) == .working && OrchestratorPresentation.tone(.verified) == .done)
        precondition(OrchestratorPresentation.phaseLabel(.stopping) == "Stopping" && OrchestratorPresentation.phaseLabel(.unknown) == "Unconfirmed",
                     "A stop is shown as stopping or unconfirmed, never assumed")
        precondition(OrchestratorPresentation.assignment(verify.id, in: result)?.engineer == "Mira")
        precondition(OrchestratorPresentation.assignment(nil, in: result) == nil)

        let lines = OrchestratorPresentation.lines(result)
        precondition(lines.map(\.text) == ["Why was two seconds rejected?", "Found it.", "Replay: eleven seconds", "No assignment"],
                     "Oldest first; a tie keeps the host's order")
        precondition(lines[0].fromPerson && !lines[1].fromPerson)
        precondition(lines[2].engineer == "Rowan" && lines[2].opensEvidence, "Evidence names its engineer and opens its record")
        precondition(!lines[3].opensEvidence && !lines[1].opensEvidence, "Only a line about an assignment opens one")
        let record = OrchestratorResult(entries: [OrchestratorEntry(kind: .evidence, text: "Trace", assignmentID: replay.id)])
        precondition(OrchestratorPresentation.evidence(record, context: result).first?.engineer == "Rowan",
                     "A record read alone takes names from the conversation")

        precondition(OrchestratorPresentation.summary(OrchestratorSummary(name: "Notifications", working: 3)) == "3 working")
        precondition(OrchestratorPresentation.summary(OrchestratorSummary(name: "Notifications", working: 3, stopped: true)) == "Stopped")
        precondition(OrchestratorPresentation.summary(OrchestratorSummary(name: "Notifications")) == nil)
        precondition(OrchestratorPresentation.name(nil) == "New Orchestrator" && OrchestratorPresentation.name(.init(name: "  ")) == "New Orchestrator")

        precondition(OrchestratorPresentation.replacesProjects(serving: true, hasSession: true, projectsServing: true, hasProjects: true))
        precondition(!OrchestratorPresentation.replacesProjects(serving: false, hasSession: true, projectsServing: true, hasProjects: false),
                     "An older host's Projects stay while no host serves Orchestrators")
        precondition(!OrchestratorPresentation.replacesProjects(serving: false, hasSession: false, projectsServing: false, hasProjects: false),
                     "No host does not imply Orchestrator support")
        precondition(OrchestratorPresentation.replacesProjects(serving: false, hasSession: true, projectsServing: false, hasProjects: false),
                     "A previously connected Orchestrator stays visible offline")

        func entry(serving: Bool = false, session: Bool = false, projects: Bool = false, rows: Bool = false) -> OrchestratorPresentation.ProjectsEntry {
            OrchestratorPresentation.entry(serving: serving, hasSession: session, projectsServing: projects, hasProjects: rows)
        }
        precondition(entry(serving: true) == .orchestrators, "A host with its switch on shows Orchestrators")
        precondition(entry() == .none, "No entry while the switch is off, unpaired, or waiting for hello")
        precondition(entry(projects: true) == .projects && entry(rows: true) == .projects, "A legacy host keeps its Projects")
        precondition(entry(serving: true, projects: true, rows: true) == .orchestrators, "Orchestrators replace Projects once a host serves them")
        precondition(entry(session: true) == .orchestrators, "A dropped host keeps showing its Orchestrators offline")

        print("PASS: Orchestrator work groups, conversation lines, and wording")
    }
}
