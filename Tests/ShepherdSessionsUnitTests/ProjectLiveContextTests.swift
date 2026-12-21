import Foundation
import Testing
import ShepherdCore
@testable import ShepherdSessions

/// What a Project's thread on Kestrel is told before each run: the words pi's project extension gives pi's.
@Suite("A Project's live context")
struct ProjectLiveContextTests {
    @Test func aCoordinatorHearsItsInstructionsDataAndRules() {
        var project = Project(name: "Checkout", goal: "Speed up checkout")
        project.settings.instructions = "Ship small PRs."
        project.memory = [ProjectMemory(text: "CI takes 9 minutes", source: "worker", createdAt: 1)]
        let block = ProjectLiveContext.block(project, projectID: project.id, coordinator: true)
        #expect(block.hasPrefix(ProjectLiveContext.marker))
        #expect(block.contains("Project instructions (set by the Project's owner") && block.contains("Ship small PRs."))
        #expect(block.contains(#""goal":"Speed up checkout""#) && block.contains(#""text":"CI takes 9 minutes""#))
        #expect(block.contains("project_resolve") && block.contains("shepherd-project-task://\(project.id.rawValue)/<taskID>"))
    }

    @Test func aWorkerDoesTheWorkAndOnlyTheNewestFactsThatFitRideAlong() {
        var project = Project(name: "Checkout")
        let fact = String(repeating: "x", count: 3000)
        project.memory = (0..<4).map { ProjectMemory(text: fact + "\($0)", source: "s", createdAt: Double($0)) }
        let block = ProjectLiveContext.block(project, projectID: project.id, coordinator: false)
        #expect(block.contains("Project instructions: none set by the owner."))
        #expect(block.contains("Do the assigned work.") && !block.contains("project_resolve"))
        #expect(!block.contains("\"goal\""), "an empty goal is left out")
        #expect(block.contains(fact + "3") && block.contains(fact + "2") && !block.contains(fact + "1"))
        #expect(block.contains(#""olderMemoryOmitted":2"#) && block.contains("ask the coordinator"))
    }

    @Test func aFailedReadSaysSoAndAWorkerOfNoProjectHearsNothing() {
        let id = ProjectID()
        #expect(ProjectLiveContext.block(nil, projectID: id, coordinator: true).contains("Project context unavailable"))
        #expect(ProjectLiveContext.block(nil, projectID: id, coordinator: false, failureCode: "no_such_project") == "")
        #expect(ProjectLiveContext.block(nil, projectID: id, coordinator: false, failureCode: "busy").contains("Project context unavailable"))
    }
}
