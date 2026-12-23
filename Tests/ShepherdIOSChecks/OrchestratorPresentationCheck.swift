import Foundation
import ShepherdCore
import ShepherdProtocol

@main
struct OrchestratorPresentationCheck {
    static func main() {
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

        print("PASS: what stands where Projects were")
    }
}
