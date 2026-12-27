import CryptoKit
import Foundation
import ShepherdCore
import ShepherdProtocol

/// A Goal loop's step across the Fleet (`fleet.dispatch.loop.v1`). The loop's Mac places a step the way New thread's Auto places a
/// thread (`dispatchUserThread`): Auto across the Fleet, or a named Mac. Off this Mac the step goes as a `loopStep` dispatch, one
/// per try of the step; the Mac that runs it starts the thread as that loop's automation agent (`SHEPHERD_LOOP_STEP`), checks its
/// report against the step's tool, and sends it back with the result (`FleetDispatchRecord.loopReport`). The cycle, its readings and
/// its journal stay on the loop's Mac. A Mac without the capability is never placed a step, and never sent one.
extension FleetDispatch {
    /// The dispatch of one try of a step: the same try sent again names the dispatch it already made; a retried step is a new one.
    static func loopStepID(_ step: FleetLoopStep) -> UUID {
        let digest = SHA256.hash(data: Data("loop-step:\(step.automationID.rawValue):\(step.cycleID.uuidString):\(step.step.rawValue):\(step.agentID.rawValue)".utf8))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    /// Whether `peer` runs a loop step for another Mac (`fleet.dispatch.loop.v1`), as its link says.
    func runsLoopSteps(_ peer: UUID) -> Bool {
        capabilities(of: peer)?.contains(RemoteProtocol.fleetDispatchLoopCapability) == true
    }

    /// Places a loop's step (server queue). `host` is a Mac's name or id, or nil for Auto. Answers `nil` when it stays on this Mac (the
    /// loop starts its thread here), the record once another Mac took it or while it waits for one, or why it can't go.
    func dispatchLoopStep(_ step: FleetLoopStep, loop: String, spaceID: SpaceID, task: String, title: String, host: String?,
                          model: String?, thinking: String?,
                          reply: @escaping (Result<FleetDispatchRecord?, FleetDispatchRefusal>) -> Void) {
        let thread = FleetUserThread(dispatchID: Self.loopStepID(step), spaceID: spaceID, task: task, title: title, host: host,
                                     model: model, thinking: thinking)
        dispatchUserThread(thread, loopStep: step, loopName: loop, reply: reply)
    }

    /// Stops the step whose thread id on this Mac is `agentID`, where another Mac runs it. False when no such step is out there.
    @discardableResult
    func cancelLoopStep(_ agentID: AgentID) -> Bool {
        guard let record = outbound.values.first(where: { $0.loopStep?.agentID == agentID && $0.state.isLive }) else { return false }
        cancel(record.id)
        return true
    }

    /// What a loop is told of a step: its state, the Mac and whether a report came. A change in any is told once (`save`). A result
    /// that is in (`delivering`) and the record that then ends (`done`) are one ending.
    static func loopStepSignature(_ record: FleetDispatchRecord) -> String {
        let state = record.state == .delivering ? FleetDispatchState.done : record.state
        return "\(state.rawValue)|\(record.targetHostName ?? "")|\(record.loopReport != nil)"
    }

    /// Tells the loop of each step this Mac placed that changed since it was last told.
    func notifyLoopSteps(in outbound: [UUID: FleetDispatchRecord]) {
        for (id, record) in outbound where record.kind == .loopStep {
            let signature = Self.loopStepSignature(record)
            guard loopStepsTold[id] != signature else { continue }
            loopStepsTold[id] = signature
            onLoopStep?(record)
        }
        for id in loopStepsTold.keys where outbound[id] == nil { loopStepsTold[id] = nil }
    }

    // MARK: Receiver

    /// The live loop step this Mac runs in `agent`'s thread for another Mac, if it is one.
    func inboundLoopStep(of agent: AgentID) -> FleetDispatchRecord? {
        inbound.values.first { $0.record.kind == .loopStep && $0.record.remoteAgentID == agent }?.record
    }

    /// Records what a step thread here reported for its loop on another Mac, checked as the loop's own Mac would check it. Sent back
    /// with the thread's result when its turn ends. Throws what the thread is told.
    func recordLoopReport(_ agent: AgentID, _ change: (FleetLoopStep, inout LoopStepReport) throws(LoopCycles.Refusal) -> Void) throws(LoopCycles.Refusal) {
        guard let (id, entry) = inbound.first(where: { $0.value.record.kind == .loopStep && $0.value.record.remoteAgentID == agent }),
              let step = entry.record.loopStep else {
            throw LoopCycles.Refusal("not_a_step", "Only a loop's step thread can report to its cycle.")
        }
        guard entry.record.state == .running, entry.expectsResult else {
            throw LoopCycles.Refusal("step_over", "This step is over, so nothing was recorded.")
        }
        var report = entry.record.loopReport ?? LoopStepReport()
        try change(step, &report)
        inbound[id]?.record.loopReport = report
        inbound[id]?.record.updatedAt = now
        save()
    }
}

extension LoopStepReport {
    /// The step's own tool was called; notes and a metric alone leave it still to come.
    var answersStep: Bool { suggestions != nil || options != nil || reflection != nil }
}
