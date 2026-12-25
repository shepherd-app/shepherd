import Foundation
import ShepherdProtocol
import Testing
@testable import ShepherdSessions

struct ClaudeBackgroundTasksTests {
    private func launch(_ id: String) -> String {
        "Command running in background with ID: \(id). Output is being written to: /tmp/tasks/\(id).output. You will be notified."
    }

    @Test func aTaskIsPutTogetherFromItsEventsInAnyOrder() {
        let listed = { (order: [Int]) -> [RPCBackgroundTask] in
            var tasks = ClaudeBackgroundTasks()
            tasks.called("call", command: "make all\nmake check")
            for step in order {
                switch step {
                case 0: tasks.started("b1", call: "call", now: 10)
                case 1: tasks.changed([("b1", "Build")], now: 10)
                default: tasks.answered("call", text: self.launch("b1"))
                }
            }
            return tasks.rows
        }
        let expected = [RPCBackgroundTask(task: NativeBackgroundTask(id: "b1", title: "Build", detail: "make all", startedAt: 10), outputFile: "/tmp/tasks/b1.output")]
        #expect(listed([0, 1, 2]) == expected)
        #expect(listed([0, 2, 1]) == expected)
        #expect(listed([1, 0, 2]) == expected)
        #expect(listed([2, 1]) == expected)
    }

    /// Whichever of its two last events comes first, a task that failed says so and keeps when it ended.
    @Test(arguments: [true, false])
    func aFinishedTaskStaysBesideOneThatRuns(noticeFirst: Bool) {
        var tasks = ClaudeBackgroundTasks()
        tasks.changed([("b1", "Build"), ("b2", "Test")], now: 10)
        if noticeFirst { tasks.ended("b1", status: "failed", now: 20) }
        tasks.changed([("b2", "Test")], now: noticeFirst ? 21 : 20)
        if !noticeFirst { tasks.ended("b1", status: "failed", now: 21) }
        #expect(tasks.rows.map(\.task.state) == [.failed, .running])
        #expect(tasks.rows[0].task.endedAt == 20)
        tasks.changed([], now: 30)
        #expect(tasks.rows.isEmpty, "nothing runs, so there is nothing to list")
    }

    @Test func aCommandThatFinishedInTheForegroundIsNoTask() {
        var tasks = ClaudeBackgroundTasks()
        tasks.called("call", command: "ls")
        tasks.answered("call", text: "README.md")
        #expect(tasks.rows.isEmpty)
    }
}
