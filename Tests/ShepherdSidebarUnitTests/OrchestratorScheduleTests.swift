import ShepherdCore
import ShepherdProtocol
import Testing
@testable import ShepherdSidebar

struct OrchestratorScheduleTests {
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
