import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdTestSupport
@testable import ShepherdSessions

/// A coordinator's reminder is saved in its Project, fires once when due (as a hidden wake-up carrying its note), is dropped if its
/// task is resolved first, and waits out a pause.
@Suite("Project reminders", .integrationTimeLimit)
struct ProjectReminderTests {
    typealias Rig = ProjectRuntimeTests.Rig

    private static func prompted(_ rig: Rig, _ agent: AgentID, _ text: String) -> Int {
        rig.agents.current[agent]?.stdin("prompt").filter { ($0["message"] as? String)?.contains(text) == true }.count ?? 0
    }

    private static func makeDue(_ rig: Rig) async throws {
        try await rig.host.server.enqueue {
            try rig.host.server.store.update { state in
                for i in state.projects[0].reminders.indices { state.projects[0].reminders[i].dueAt = Date().timeIntervalSince1970 * 1000 - 1 }
            }
        }
    }

    private static func start(_ rig: Rig, _ project: Project) async throws -> AgentID {
        let coordinator = try #require(try await rig.perform(project.id, .message(operationID: UUID(), text: "start")).coordinatorAgentID)
        try await eventually("coordinator prompted") { rig.agents.current[coordinator]?.stdin("prompt").count == 1 }
        return coordinator
    }

    @Test func aReminderSurvivesARestartAndFiresOnceWhenDue() async throws {
        let rig = try Rig()
        let project = try await rig.create()
        let coordinator = try await Self.start(rig, project)
        _ = try await rig.perform(project.id, .setReminder(operationID: UUID(), delaySeconds: 3600, note: "Check the deploy"))
        #expect(rig.host.server.state.projects[0].reminders.map(\.note) == ["Check the deploy"])
        rig.host.server.onProjectRuntimeLaunch = nil
        rig.host.stop(keepFiles: true)

        let restarted = try Rig(dir: rig.host.dir); defer { restarted.stop() }
        let saved = try #require(restarted.host.server.state.projects.first)
        #expect(saved.reminders.count == 1 && !saved.messages.contains { $0.reminder != nil }, "saved, and not due yet")
        try await Self.makeDue(restarted)
        await restarted.host.server.wakeProjectsInterruptedByRestart()
        try await eventually("the coordinator is woken with its note") { Self.prompted(restarted, coordinator, "Check the deploy") == 1 }
        let due = restarted.agents.current[coordinator]?.stdin("prompt").compactMap { $0["message"] as? String }.first { $0.contains("Check the deploy") }
        #expect(due.flatMap(projectInputMark) == NativeProjectInput(kind: .reminder), "marked as the owner's wake-up, not the person's words")
        try await eventually("delivered") { restarted.host.server.state.projects[0].messages.contains { $0.reminder != nil && $0.phase == .delivered } }
        let after = restarted.host.server.state.projects[0]
        #expect(after.reminders.isEmpty)
        let wake = try #require(after.messages.first { $0.reminder != nil })
        #expect(ProjectWakeups.operations(after).contains(wake.id), "the person's conversation never draws it")

        // Once: re-arming, another firing pass and the next turn bring nothing back.
        try await restarted.host.server.enqueue { restarted.host.server.armProjectReminders(); restarted.host.server.fireDueProjectReminders() }
        _ = try await restarted.perform(project.id, .message(operationID: UUID(), text: "anything new?"))
        try await eventually("the next turn") { Self.prompted(restarted, coordinator, "anything new?") == 1 }
        #expect(Self.prompted(restarted, coordinator, "Check the deploy") == 1)
        #expect(restarted.host.server.state.projects[0].messages.filter { $0.reminder != nil }.count == 1)
    }

    @Test func aResolvedTasksReminderNeverFires() async throws {
        let rig = try Rig(); defer { rig.stop() }
        let project = try await rig.create(), space = try #require(project.linkedSpaces.first?.spaceID)
        let coordinator = try await Self.start(rig, project)
        _ = try await rig.perform(project.id, .assign(operationID: UUID(), spaceID: space, title: "Quick", prompt: "hello"))
        try await eventually("task settled") { rig.host.server.state.projects[0].tasks.first?.phase == .settled }
        let task = try #require(rig.host.server.state.projects[0].tasks.first)
        _ = try await rig.perform(project.id, .setReminder(operationID: UUID(), taskID: task.id, delaySeconds: 600, note: "Task check"))
        _ = try await rig.perform(project.id, .setReminder(operationID: UUID(), delaySeconds: 600, note: "Project check"))
        // Resolving cancels the task's reminder; the Project-level one stays.
        _ = try await rig.perform(project.id, .resolve(taskID: task.id, operationID: UUID()))
        #expect(rig.host.server.state.projects[0].reminders.map(\.note) == ["Project check"])
        do {
            _ = try await rig.perform(project.id, .setReminder(operationID: UUID(), taskID: task.id, delaySeconds: 600, note: "Too late"))
            Issue.record("A resolved task took a reminder")
        } catch let error as LogicalProjectsError { #expect(error.code == "task_resolved") }

        // One that outlived its task's resolution is dropped when it comes due; the Project-level one still fires.
        try await rig.host.server.enqueue {
            try rig.host.server.store.update { $0.projects[0].reminders.append(.init(id: UUID(), taskID: task.id, note: "Stale check", dueAt: 0)) }
        }
        try await Self.makeDue(rig)
        try await rig.host.server.enqueue { rig.host.server.armProjectReminders() }
        try await eventually("the Project-level reminder wakes the coordinator") { Self.prompted(rig, coordinator, "Project check") == 1 }
        let after = rig.host.server.state.projects[0]
        #expect(after.reminders.isEmpty)
        #expect(!after.messages.contains { $0.text.contains("Stale check") } && Self.prompted(rig, coordinator, "Stale check") == 0)
    }

    @Test func aPausedProjectHoldsItsReminderUntilResume() async throws {
        let rig = try Rig(); defer { rig.stop() }
        let project = try await rig.create()
        let coordinator = try await Self.start(rig, project)
        _ = try await rig.perform(project.id, .setReminder(operationID: UUID(), delaySeconds: 600, note: "After the pause"))
        _ = try await rig.perform(project.id, .pause)
        try await eventually("paused") { rig.host.server.state.projects[0].paused && !rig.host.server.state.projects[0].interruptPending }
        try await Self.makeDue(rig)
        let alarm = try await rig.host.server.enqueue { () -> Bool in
            rig.host.server.armProjectReminders(); rig.host.server.fireDueProjectReminders()
            return rig.host.server.projectReminderAlarm != nil
        }
        #expect(!alarm, "nothing is armed for a paused Project")
        let held = rig.host.server.state.projects[0]
        #expect(held.reminders.count == 1 && !held.messages.contains { $0.reminder != nil })

        _ = try await rig.perform(project.id, .resume)
        try await eventually("delivered on resume") { Self.prompted(rig, coordinator, "After the pause") == 1 }
        #expect(rig.host.server.state.projects[0].reminders.isEmpty)
    }
}
