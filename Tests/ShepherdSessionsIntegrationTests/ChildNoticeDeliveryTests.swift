import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdTestSupport

@Suite("Child notice delivery", .integrationTimeLimit)
struct ChildNoticeDeliveryTests {
    private struct Send {
        let text: String
        let trigger: Bool
        let finish: (HostChildren.Delivery) -> Void
    }

    private func makeRuntime(_ root: URL, deliveries: Locked<[Send]>) -> HostChildren {
        let config = HostChildren.Configuration(agentID: AgentID(), parentEngine: .kestrel, owner: "fixture", cwd: root.path,
                                                root: root, subagents: root, defaults: .init(), userHome: root.path, display: false,
                                                launcher: ChildLauncher(instructionsDirectory: root, userHome: root.path, environment: [:]))
        return HostChildren(configuration: config, host: .init(parentModel: { (nil, nil) }, piModels: { [] }, parentMessages: { [] },
                                                             publish: { _ in }, deliver: { text, trigger, finish in
            deliveries.withValue { $0.append(Send(text: text, trigger: trigger, finish: finish)) }
        }))
    }

    @Test func rejectionRetriesButLateAcceptanceCannotConsumeANewerQuestion() async throws {
        let sends = Locked<[Send]>([])
        let runtime = makeRuntime(try makeScratchDirectory("outbox"), deliveries: sends)
        defer { runtime.shutdown() }
        runtime.enqueueNotice("a", "first")
        try await eventually("initial delivery") { sends.current.count == 1 }
        sends.current[0].finish(.rejected)
        try await eventually("safe retry") { sends.current.count == 2 }
        #expect(sends.current.allSatisfy { $0.text == "first" && $0.trigger })
        runtime.parentEvent(.agentStart)
        runtime.enqueueNotice("a", "second?", question: true)
        runtime.parentEvent(.agentSettled)
        sends.current[1].finish(.accepted)
        try await eventually("replacement delivered even after a fast parent settled") { sends.current.count == 3 }
        #expect(sends.current[2].text.contains("second?"))
        sends.current[2].finish(.accepted)
        runtime.parentEvent(.agentStart)
        runtime.parentEvent(.agentSettled)
        runtime.ticks.sync {}
        #expect(sends.current.count == 3)
    }

    @Test func deletingTheQueuedPromptReleasesTheWaitingContinuation() async throws {
        let sends = Locked<[Send]>([])
        let runtime = makeRuntime(try makeScratchDirectory("withdraw"), deliveries: sends)
        defer { runtime.shutdown() }
        runtime.parentEvent(.agentStart)
        runtime.parentInput()
        runtime.enqueueNotice("a", "result")
        runtime.parentEvent(.agentSettled)
        runtime.ticks.sync {}
        #expect(sends.current.isEmpty)
        #expect(runtime.continuationNotices(forNewInput: true).map(\.content) == ["result"])
        runtime.parentInput(waiting: false)
        try await eventually("withdrawn prompt releases child result") { sends.current.count == 1 }
        #expect(sends.current[0].trigger)
        sends.current[0].finish(.accepted)
    }

    /// A thread changing harness gives the parent no further turn to take a held result in.
    @Test(arguments: ["queued message", "stop"])
    func aMoveDeliversAHeldResultAsContextOnly(_ hold: String) async throws {
        let sends = Locked<[Send]>([])
        let runtime = makeRuntime(try makeScratchDirectory("move"), deliveries: sends)
        defer { runtime.shutdown() }
        runtime.parentEvent(.agentStart)
        if hold == "stop" { runtime.parentStopped(explicit: true) } else { runtime.parentInput() }
        runtime.enqueueNotice("a", "result")
        runtime.deliverForMove()
        runtime.ticks.sync {}
        #expect(sends.current.isEmpty, "never into a running turn")
        runtime.parentEvent(.agentSettled)
        runtime.ticks.sync {}
        #expect(sends.current.isEmpty)

        runtime.deliverForMove()
        try await eventually("the held result") { sends.current.count == 1 }
        #expect(sends.current[0].text == "result" && !sends.current[0].trigger)
        #expect(runtime.hasPendingResult, "until it is acknowledged")
        runtime.deliverForMove()
        runtime.ticks.sync {}
        #expect(sends.current.count == 1)
        sends.current[0].finish(.accepted)
        #expect(!runtime.hasPendingResult)
        #expect(!runtime.lock.withLock { runtime.parentWorking })
    }

    @Test func aMoveLeavesAnOrdinaryResultToWakeTheParent() async throws {
        let sends = Locked<[Send]>([])
        let runtime = makeRuntime(try makeScratchDirectory("move-wake"), deliveries: sends)
        defer { runtime.shutdown() }
        runtime.enqueueNotice("a", "result")
        runtime.deliverForMove()
        try await eventually("the wake") { sends.current.count == 1 }
        #expect(sends.current[0].trigger)
        sends.current[0].finish(.accepted)
        runtime.ticks.sync {}
        #expect(sends.current.count == 1)
    }

    @Test func continuingGoalGetsBothKindsOfNoticeWithoutASecondWake() async throws {
        let sends = Locked<[Send]>([])
        let runtime = makeRuntime(try makeScratchDirectory("goal-boundary"), deliveries: sends)
        defer { runtime.shutdown() }
        runtime.parentEvent(.agentStart)
        runtime.enqueueNotice("a", "report", wake: false)
        runtime.enqueueNotice("b", "question?", question: true)
        let batch = runtime.continuationNotices()
        #expect(batch.map(\.content) == ["report", "question?"])
        #expect(runtime.continuationNotices().count == 2, "writing a response alone is not delivery")
        var receipt = RPCMessage(role: "custom", content: [])
        receipt.customType = "shepherd-child"
        receipt.details = .object(["childReceipts": .array(batch.map { .string($0.token.uuidString) })])
        let wire = try JSONEncoder().encode(receipt)
        runtime.parentEvent(.messageEnd(message: try JSONDecoder().decode(RPCMessage.self, from: wire)))
        runtime.parentEvent(.agentSettled)
        runtime.ticks.sync {}
        #expect(sends.current.isEmpty)
    }

    @Test func compactionCannotSwallowAWake() async throws {
        let sends = Locked<[Send]>([])
        let runtime = makeRuntime(try makeScratchDirectory("compacting"), deliveries: sends)
        defer { runtime.shutdown() }
        runtime.parentEvent(.compactionStart(reason: nil))
        runtime.enqueueNotice("a", "ready")
        runtime.ticks.sync {}
        #expect(sends.current.isEmpty)
        runtime.parentEvent(.compactionEnd(reason: nil, result: nil, aborted: false, willRetry: false, errorMessage: nil))
        try await eventually("post-compaction wake") { sends.current.count == 1 }
        #expect(sends.current[0].trigger)
        sends.current[0].finish(.accepted)
    }

    @Test func restartRecoversUnconfirmedContextWithoutRestartingWork() async throws {
        let root = try makeScratchDirectory("notice-recovery").appendingPathComponent("children", isDirectory: true)
        let sends = Locked<[Send]>([])
        let runtime = makeRuntime(root, deliveries: sends)
        runtime.enqueueNotice("workflow", "unconfirmed")
        try await eventually("attempted") { sends.current.count == 1 }
        sends.current[0].finish(.unknown)
        runtime.flushNotices()
        runtime.ticks.sync {}
        #expect(sends.current.count == 1)
        runtime.shutdown()
        let reopened = makeRuntime(root, deliveries: sends)
        HostChildren.noticeIO.sync { reopened.restore() }
        try await eventually("recovered without waking") { sends.current.count == 2 }
        #expect(!sends.current[1].trigger)
        #expect(sends.current[1].text == "unconfirmed")
        sends.current[1].finish(.accepted)
        reopened.ticks.sync {}
        reopened.shutdown()
        let last = makeRuntime(root, deliveries: sends)
        defer { last.shutdown() }
        HostChildren.noticeIO.sync { last.restore() }
        last.ticks.sync {}
        #expect(sends.current.count == 2)
    }
}
