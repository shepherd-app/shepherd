import Foundation
import Testing
import ShepherdProtocol
@testable import ShepherdSessions

/// Frames as Muse Code 1.5's serve protocol sends them: a monitor's call, a shell command still going and a subagent keep
/// their items open after the turn, and Muse Code takes a turn of its own as the work ends.
@Suite("Muse Code background work")
struct MuseBackgroundTests {
    private typealias Fixture = MuseAdapterTests.Fixture

    private static var monitor: MuseFrame { [
        "kind": "toolCall", "itemId": "m", "turnId": "t1", "tool": "monitor", "callId": "watch", "status": "inProgress",
        "args": #"{"command":"sleep 60","description":"watch the queue"}"#,
    ] }

    private func waiting() throws -> (Fixture, MuseBridge) {
        let fixture = Fixture(), bridge = try fixture.open()
        try bridge.event("turn/started", ["turnId": "t1"])
        try bridge.event("item/started", ["item": Self.monitor])
        try bridge.event("turn/completed", ["turnId": "t1", "terminal": "completed"])
        return (fixture, bridge)
    }

    private func events(_ fixture: Fixture, _ type: String) -> [MuseFrame] { fixture.host.filter { $0["type"] as? String == type } }
    private func results(_ fixture: Fixture) -> [MuseFrame] {
        fixture.host.compactMap { $0["message"] as? MuseFrame }.filter { $0["role"] as? String == "toolResult" }
    }
    private func text(_ message: MuseFrame?) -> String? { (message?["content"] as? [MuseFrame])?.first?["text"] as? String }

    private func finished(_ status: String) -> MuseFrame {
        Self.monitor.merging(["status": status, "visibleOutput": #"{"work_id":"w","message":"Monitor started"}"#]) { $1 }
    }

    @Test func aRunWaitsForItsMonitorAndEndsAfterTheTurnAboutIt() throws {
        let (fixture, bridge) = try waiting()
        #expect(events(fixture, "background_wait").last?["on"] as? String == "watch the queue")
        #expect(events(fixture, "agent_end").isEmpty)
        try bridge.event("monitor/inboxItemAdmitted", ["taskId": "m", "eventKind": "stdout_line", "body": "tick"])
        #expect(events(fixture, "tool_execution_update").count == 1)
        try bridge.event("turn/started", ["turnId": "t2"])
        #expect(events(fixture, "background_wait").last?["on"] == nil && events(fixture, "agent_start").count == 1)
        try bridge.event("item/completed", ["item": finished("completed")])
        // The same call, not a second one, and it shows what the watch printed.
        #expect(events(fixture, "tool_execution_start").count == 1)
        #expect(text(results(fixture).last) == "tick")
        try bridge.event("turn/completed", ["turnId": "t2", "terminal": "completed"])
        #expect(events(fixture, "agent_end").count == 1 && events(fixture, "agent_settled").count == 1)
    }

    @Test(arguments: [("completed", false, nil), ("failed", true, nil), ("cancelled", true, "aborted")] as [(String, Bool, String?)])
    func aWatchSaysHowItEnded(status: String, isError: Bool, stop: String?) throws {
        let (fixture, bridge) = try waiting()
        try bridge.event("item/completed", ["item": finished(status)])
        let result = try #require(results(fixture).last)
        #expect(result["isError"] as? Bool == isError && result["stopReason"] as? String == stop)
        #expect(events(fixture, "tool_execution_end").count == (stop == nil ? 1 : 0))
        // Muse Code takes no turn about it: the run still ends.
        #expect(bridge.deadline != nil && events(fixture, "agent_end").isEmpty)
        try bridge.tick(now: Date().addingTimeInterval(MuseBridge.followUpWait + 1))
        #expect(events(fixture, "agent_settled").count == 1)
        #expect(events(fixture, "background_wait").last?["on"] == nil)
    }

    @Test(arguments: [("completed", "completed"), ("failed", "error")])
    func aStopHookHearsHowTheTurnThatWaitedEnded(terminal: String, outcome: String) throws {
        let fixture = Fixture(), bridge = try fixture.open()
        try bridge.receiveHost(["type": "set_settle_gate", "id": "gate", "enabled": true])
        try bridge.event("turn/started", ["turnId": "t1"])
        try bridge.event("item/started", ["item": Self.monitor])
        try bridge.event("turn/completed", ["turnId": "t1", "terminal": terminal])
        try bridge.event("item/completed", ["item": finished("completed")])
        try bridge.tick(now: Date().addingTimeInterval(MuseBridge.followUpWait + 1))
        #expect(events(fixture, "settle_gate_request").last?["outcome"] as? String == outcome)
    }

    @Test func aShellCommandStillGoingIsWaitedForAndAForegroundOneCutOffIsNot() throws {
        for (terminal, waits) in [("completed", true), ("failed", false)] {
            let fixture = Fixture(), bridge = try fixture.open()
            try bridge.event("turn/started", ["turnId": "t1"])
            try bridge.event("item/started", ["item": ["kind": "toolCall", "itemId": "b", "turnId": "t1", "tool": "bash", "callId": "c",
                                                       "args": #"{"command":"make","description":"slow build"}"#] as MuseFrame])
            try bridge.event("turn/completed", ["turnId": "t1", "terminal": terminal])
            #expect((events(fixture, "background_wait").last?["on"] as? String == "slow build") == waits)
            #expect(events(fixture, "agent_settled").isEmpty == waits)
        }
    }

    @Test func stopEndsTheWorkAndCancelsTheTurnMuseTakesAboutIt() throws {
        let (fixture, bridge) = try waiting()
        try bridge.event("item/started", ["item": ["kind": "subagent", "itemId": "s", "turnId": "t1", "status": "inProgress",
                                                   "controlStatus": "running", "subagentId": "subagent-1", "objective": "look"] as MuseFrame])
        #expect(events(fixture, "background_wait").last?["on"] as? String == "look, watch the queue")
        try bridge.receiveHost(["type": "abort", "id": "stop"])
        _ = try fixture.params("task/stopAll")
        #expect(try fixture.params("subagent/stop")["subagentId"] as? String == "subagent-1")
        #expect(results(fixture).last?["stopReason"] as? String == "aborted")
        #expect(events(fixture, "agent_settled").count == 1)
        // Its item's end, and the turn Muse Code begins to report it, are not news.
        let sent = fixture.host.count
        try bridge.event("turn/started", ["turnId": "wake"])
        #expect(try fixture.params("turn/interrupt")["turnId"] as? String == "wake")
        try bridge.event("item/completed", ["item": finished("cancelled")])
        try bridge.event("item/completed", ["item": ["kind": "agentMessage", "itemId": "a", "turnId": "wake", "text": "stopped"] as MuseFrame])
        try bridge.event("turn/completed", ["turnId": "wake", "terminal": "cancelled"])
        #expect(fixture.host.count == sent)
    }

    private func gated() throws -> (Fixture, MuseBridge) {
        let fixture = Fixture(), bridge = try fixture.open()
        try bridge.receiveHost(["type": "set_settle_gate", "id": "gate", "enabled": true])
        try bridge.event("turn/started", ["turnId": "t1"])
        try bridge.event("item/started", ["item": Self.monitor])
        try bridge.event("turn/completed", ["turnId": "t1", "terminal": "completed"])
        return (fixture, bridge)
    }

    /// A Stop hook holds the stopped run's end open while Muse Code's turn about the stopped work arrives.
    @Test func stopCancelsMusesTurnWhileAStopHookStillHoldsTheRunsEnd() throws {
        let (fixture, bridge) = try gated()
        try bridge.receiveHost(["type": "abort", "id": "stop"])
        #expect(events(fixture, "settle_gate_request").last?["outcome"] as? String == "aborted")
        try bridge.event("turn/started", ["turnId": "wake"])
        #expect(try fixture.params("turn/interrupt")["turnId"] as? String == "wake")
    }

    @Test func stopDuringATurnEndsAWatchItStarted() throws {
        let fixture = Fixture(), bridge = try fixture.open()
        try bridge.event("turn/started", ["turnId": "t1"])
        try bridge.event("item/started", ["item": Self.monitor])
        try bridge.receiveHost(["type": "abort", "id": "stop"])
        _ = try fixture.params("task/stopAll")
        #expect(try fixture.params("turn/interrupt")["turnId"] as? String == "t1")
        #expect(results(fixture).last?["stopReason"] as? String == "aborted")
    }

    @Test func aSubagentWithItsResultReadyIsNoLongerWaitedFor() throws {
        let fixture = Fixture(), bridge = try fixture.open()
        try bridge.event("turn/started", ["turnId": "t1"])
        var agent: MuseFrame = ["kind": "subagent", "itemId": "s", "turnId": "t1", "status": "inProgress", "controlStatus": "running",
                                "subagentId": "subagent-1", "objective": "look"]
        try bridge.event("item/started", ["item": agent])
        try bridge.event("turn/completed", ["turnId": "t1", "terminal": "completed"])
        agent["controlStatus"] = "resultReady"
        try bridge.event("item/updated", ["item": agent])
        #expect(bridge.deadline != nil)
    }

    @Test func aThreadWhoseMuseCodeGoesSaysWhatStoppedWithIt() throws {
        let (fixture, bridge) = try waiting()
        try bridge.disconnected()
        #expect(results(fixture).last?["stopReason"] as? String == "aborted")
        let note = fixture.host.compactMap { $0["message"] as? MuseFrame }.last
        #expect(note?["content"] as? String == "Stopped with Muse Code, unfinished: watch the queue")
    }
}
