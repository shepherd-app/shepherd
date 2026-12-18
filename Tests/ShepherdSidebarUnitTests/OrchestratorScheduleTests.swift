import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import Testing
@testable import ShepherdSidebar

struct OrchestratorScheduleTests {
    @MainActor @Test func staleActionsNeverDispatchTheNewlyDisplayedQueue() async throws {
        var lead = OrchestratorSummary(name: "Build", revision: 1)
        var actions: [OrchestratorScheduleAction] = []
        let client = OrchestratorClient { request in
            if case .schedule(_, _, _, let action) = request { actions.append(action) }
            var team = OrchestratorResult(leads: [lead])
            team.schedule = []
            return team
        }
        client.select(lead.id)
        await client.refresh()
        let displayed = try #require(client.thread)
        lead.revision += 1
        await client.refresh()
        #expect(!(await client.schedule(.dispatch, displayed: displayed)))
        let current = try #require(client.thread)
        #expect(await client.schedule(.dispatch, displayed: current))
        lead = .init(name: "Release", revision: lead.revision)
        client.select(lead.id)
        await client.refresh()
        #expect(!(await client.schedule(.dispatch, displayed: current)))
        #expect(actions == [.dispatch])
    }

    @Test func movingWithinPriorityPreservesHiddenItemsAndExcludesRunningWork() {
        func item(_ position: Int?, priority: Int = 0) -> OrchestratorScheduleItem {
            var job = OrchestratorAssignment(engineerID: .init(), spaceID: .init(), title: "Review")
            job.schedule = .init(priority: priority)
            return .init(job, position: position, blockers: [])
        }
        let urgent = item(1, priority: 1), first = item(2), hidden = item(3), last = item(4), active = item(nil)
        let queue = PendingAssignments([active, urgent, first, hidden, last])
        #expect(queue.move(last.id, to: first.id) == .reorder(assignmentIDs: [urgent.id, last.id, first.id, hidden.id]))
        #expect(queue.move(first.id, to: last.id) == .reorder(assignmentIDs: [urgent.id, hidden.id, last.id, first.id]))
        #expect(queue.move(first.id, to: urgent.id) == nil)
        #expect(queue.move(last.id, to: active.id) == nil)
        #expect(queue.move(AssignmentID(), to: last.id) == nil)
        #expect(queue.destinations(for: first.id).first == nil)
        #expect(queue.destinations(for: first.id).down == hidden.id)
        #expect(queue.destinations(for: last.id).first == first.id)
    }
}
