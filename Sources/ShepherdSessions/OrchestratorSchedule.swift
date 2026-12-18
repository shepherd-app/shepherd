import Foundation
import ShepherdCore
import ShepherdProtocol

extension OrchestratorTeam {
    /// Pending deliveries already carry a durable FIFO order. Reorder only their slots, never the
    /// lead's inbox or delivered turns. Equal priorities keep this order across loads and wakeups.
    var pendingIndices: [Int] {
        turns.indices.filter { !turns[$0].delivered && turns[$0].assignment != nil }
    }

    var dispatchIndices: [Int] {
        var priorities: [AssignmentID: Int] = [:]
        for job in assignments { priorities[job.id] = job.schedule?.priority ?? 0 }
        let pending = pendingIndices.sorted { lhs, rhs in
            let a = turns[lhs].assignment.flatMap { priorities[$0] } ?? 0
            let b = turns[rhs].assignment.flatMap { priorities[$0] } ?? 0
            return a == b ? lhs < rhs : a > b
        }
        var ordered = pending.makeIterator()
        return turns.indices.compactMap { index in
            if turns[index].delivered { return nil }
            return turns[index].assignment == nil ? index : ordered.next()
        }
    }

    mutating func setSchedule(_ options: OrchestratorScheduleOptions, for id: AssignmentID) throws {
        let i = try index(id)
        guard (-100...100).contains(options.priority ?? 0) else {
            throw OrchestrationError("Priority must be between -100 and 100.")
        }
        var stack = options.dependencies ?? []
        guard Set(stack).count == stack.count else { throw OrchestrationError("List each prerequisite once.") }
        // Iterative, so a chain of many legitimate assignments cannot overflow the stack.
        var visited = Set<AssignmentID>()
        while let next = stack.popLast() {
            guard next != id else { throw OrchestrationError("Assignments cannot depend on themselves, even indirectly.") }
            guard visited.insert(next).inserted else { continue }
            let dependency = assignments[try index(next)]
            stack.append(contentsOf: dependency.schedule?.dependencies ?? [])
        }
        assignments[i].schedule = options
    }

    /// Called only after a receipt miss, by the owner on behalf of a live lead or a viewer.
    /// Unlike a chat draft, these decisions depend on exactly the queue the caller inspected.
    mutating func schedule(_ action: OrchestratorScheduleAction, expectedRevision: Int) throws -> OrchestratorEntry {
        guard expectedRevision >= (scheduleRevision ?? summary.revision), expectedRevision <= summary.revision else {
            throw OrchestrationError("The queue changed. Refresh and try again.")
        }
        guard !summary.stopped, !held else { throw OrchestrationError("The team is stopped or held.") }
        switch action {
        case .dispatch:
            return .init(kind: .progress, text: "Requested dispatch of eligible assignments.")
        case .reorder(let ids):
            let slots = pendingIndices
            var pending: [AssignmentID: OrchestratorDelivery] = [:]
            for slot in slots {
                if let id = turns[slot].assignment { pending[id] = turns[slot] }
            }
            guard !ids.isEmpty, ids.count == slots.count, ids.count == pending.count, Set(ids) == Set(pending.keys) else {
                throw OrchestrationError("Reorder needs every pending assignment exactly once.")
            }
            for (slot, id) in zip(slots, ids) {
                guard let turn = pending[id] else { throw OrchestrationError("Missing pending assignment.") }
                turns[slot] = turn
            }
            return .init(kind: .progress, text: "Reordered pending assignments within priority levels.")
        case .priority(let id, _), .pause(let id), .resume(let id), .dependencies(let id, _):
            let i = try index(id)
            let work = assignments[i]
            guard permits(work), work.phase == .queued || work.phase == .waiting,
                  turns.contains(where: { $0.assignment == id && $0.attempt == work.attemptID && !$0.delivered }) else {
                throw OrchestrationError("Only pending assignments in an active scope can be scheduled.")
            }
            var options = work.schedule ?? .init()
            let note: String
            switch action {
            case .priority(_, let value):
                options.priority = value
                note = "Changed priority to \(value)."
            case .pause:
                options.paused = true
                note = "Paused before dispatch."
            case .resume:
                guard options.paused == true else { throw OrchestrationError("This assignment is not paused.") }
                options.paused = false
                note = "Resumed scheduling. Other launch requirements still apply."
            case .dependencies(_, let requires):
                options.dependencies = requires
                note = "Updated prerequisites: \(requires.count) assignments must be verified."
            default: throw OrchestrationError("Expected an assignment control.")
            }
            try setSchedule(options, for: id)
            assignments[i].updatedAt = Date()
            return .init(kind: .progress, text: note, assignmentID: id, attemptID: work.attemptID)
        }
    }
}
