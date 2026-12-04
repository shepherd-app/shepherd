import Foundation
import Testing
import ShepherdCore
@testable import ShepherdSessions

/// Which worker events still earn the coordinator a turn: only one about the task's current, unresolved activation.
@Suite struct ProjectSpentEventTests {
    private func project(_ phase: ProjectTask.Phase) -> (Project, ProjectTask) {
        var p = Project(name: "Sample App")
        var task = ProjectTask(operationID: UUID(), spaceID: SpaceID(), title: "Write the README", prompt: "write", phase: phase)
        if phase == .waiting { task.question = "Funny or serious?" }
        p.tasks = [task]
        return (p, task)
    }

    private func event(_ kind: ProjectEventSource.Kind, _ task: ProjectTask, operation: UUID? = nil) -> ProjectMessage {
        ProjectMessage(id: UUID(), text: "Worker event", source: .init(kind: kind, taskID: task.id, operationID: operation ?? task.operationID,
                                                                       workerAgentID: task.workerAgentID, sessionID: "s"))
    }

    @Test func aCurrentActivationStillWakesTheCoordinator() {
        let (settled, task) = project(.settled)
        #expect(!SessionServer.projectEventIsSpent(event(.settled, task), in: settled))
        #expect(!SessionServer.projectEventIsSpent(event(.failed, task), in: settled))
        let (waiting, asking) = project(.waiting)
        #expect(!SessionServer.projectEventIsSpent(event(.question, asking), in: waiting))
    }

    @Test func aResolvedTaskOrAReplacedActivationIsSpent() {
        let (resolved, task) = project(.resolved)
        #expect(SessionServer.projectEventIsSpent(event(.settled, task), in: resolved))
        let (settled, current) = project(.settled)
        #expect(SessionServer.projectEventIsSpent(event(.failed, current, operation: UUID()), in: settled),
                "a follow-up replaced the activation this event reports on")
    }

    @Test func aSettledActivationWhoseResultTheCoordinatorReadIsSpent() {
        let (settled, task) = project(.settled)
        #expect(SessionServer.projectEventIsSpent(event(.settled, task), in: settled, resultsRead: [task.operationID]))
        #expect(!SessionServer.projectEventIsSpent(event(.settled, task), in: settled, resultsRead: [UUID()]), "another activation's read")
        #expect(!SessionServer.projectEventIsSpent(event(.failed, task), in: settled, resultsRead: [task.operationID]),
                "a failed launch is news the result read does not carry")
    }

    @Test func aQuestionNoLongerOpenOrAlreadyAnsweredIsSpent() {
        let (running, task) = project(.running)
        #expect(SessionServer.projectEventIsSpent(event(.question, task), in: running))
        var (waiting, asking) = project(.waiting)
        waiting.tasks[0].pendingAnswer = .init(operationID: UUID(), sessionID: "s", generation: "g", dialogID: "d", request: Data())
        #expect(SessionServer.projectEventIsSpent(event(.question, asking), in: waiting), "the person's answer is already held")
    }

    @Test func aPersonsMessageOrAnUnknownTaskIsNeverSpent() {
        let (resolved, task) = project(.resolved)
        #expect(!SessionServer.projectEventIsSpent(ProjectMessage(id: UUID(), text: "thanks"), in: resolved))
        var other = task; other.id = ProjectTaskID()
        #expect(!SessionServer.projectEventIsSpent(event(.settled, other), in: resolved))
    }
}
