import Foundation
import ShepherdCore
import ShepherdProtocol
import Testing
@testable import ShepherdApp

/// A Project's accepted messages the transcript has not taken in: ones that really wait are the composer's shared Up next (read-only,
/// from the owner's queue), ones on their way and outcomes stay in the transcript with their note, and each message is drawn in exactly
/// one place.
@Suite("Project held messages")
@MainActor
struct ProjectHeldMessagesTests {
    private func message(_ text: String, _ phase: ProjectMessage.Phase, images: [ProjectInputImage]? = nil) -> ProjectMessage {
        ProjectMessage(id: UUID(), text: text, phase: phase, images: images)
    }

    /// Nothing queued ahead and the coordinator idle: the send goes straight into the conversation as "Sending…", the way an ordinary
    /// thread's does, and Up next never shows it. Queued and handed off alike.
    @Test func aDirectSendGoesStraightToTheConversation() {
        for phase in [ProjectMessage.Phase.queued, .delivering] {
            let sent = message("now", phase)
            let held = ProjectHeldMessages.held(messages: [sent], consumed: [])
            #expect(ProjectHeldMessages.upNext(held).queue.isEmpty, "\(phase): no stop in Up next")
            #expect(held.filter { !$0.waiting }.map(\.id) == [sent.id], "\(phase): drawn in the transcript")
            #expect(held.map(\.note) == ["Sending…"])
        }
    }

    /// The coordinator is mid-turn: a queued message waits in Up next, never as a sent bubble.
    @Test func aMessageSentWhileTheCoordinatorRunsWaitsInUpNext() {
        let queued = message("next", .queued)
        let held = ProjectHeldMessages.held(messages: [queued], blocked: true, consumed: [])
        let upNext = ProjectHeldMessages.upNext(held)
        #expect(upNext.queue.map(\.id) == [queued.id] && upNext.queue.map(\.state) == [.queued])
        #expect(held.filter { !$0.waiting }.isEmpty, "nothing for the transcript")
        #expect(held.map(\.note) == ["Waiting to send"])
    }

    /// An idle coordinator, but earlier messages the owner has not handed over yet (the person's or a worker report's): each later
    /// one waits behind them, in the owner's order. Only the head goes on.
    @Test func aMessageBehindQueuedOnesWaitsInOrder() {
        let first = message("first", .queued), second = message("second", .queued), third = message("third", .queued)
        let held = ProjectHeldMessages.held(messages: [first, second, third], consumed: [])
        #expect(held.filter { !$0.waiting }.map(\.id) == [first.id], "the head is on its way")
        #expect(ProjectHeldMessages.upNext(held).queue.map(\.id) == [second.id, third.id], "the rest wait, in order")

        let handingOff = message("handing off", .delivering), after = message("after", .queued)
        #expect(ProjectHeldMessages.upNext(ProjectHeldMessages.held(messages: [handingOff, after], consumed: [handingOff.id])).queue.map(\.id)
                == [after.id], "behind a handoff the transcript already shows")
        let report = ProjectMessage(id: UUID(), text: "report", phase: .queued,
                                    source: ProjectEventSource(kind: .settled, taskID: ProjectTaskID(), operationID: UUID(), workerAgentID: AgentID(), sessionID: nil))
        let mine = message("mine", .queued)
        #expect(ProjectHeldMessages.upNext(ProjectHeldMessages.held(messages: [report, mine], consumed: [])).queue.map(\.id) == [mine.id],
                "a worker report ahead is a turn too")
        let old = [message("refused", .failed), message("lost", .unknown), message("done", .delivered)]
        #expect(ProjectHeldMessages.upNext(ProjectHeldMessages.held(messages: old + [mine], consumed: [])).queue.isEmpty,
                "outcomes the owner will not send again are not ahead of anything")
    }

    /// One message through a busy turn, the turn's end, the handoff and pi's own row: in Up next or the transcript, exactly one of
    /// them, at every step, then the transcript's alone. A handoff that pi takes while a turn runs (it queues it natively) stays out
    /// of Up next: it has left the owner.
    @Test func aMessageIsDrawnOnceAcrossTheBusyIdleTransition() {
        let id = UUID()
        func drawn(_ phase: ProjectMessage.Phase, running: Bool, consumed: Set<UUID> = []) -> (upNext: Int, transcript: Int) {
            let held = ProjectHeldMessages.held(messages: [ProjectMessage(id: id, text: "steady", phase: phase)], blocked: running, consumed: consumed)
            return (ProjectHeldMessages.upNext(held).queue.count, held.filter { !$0.waiting }.count)
        }
        #expect(drawn(.queued, running: true) == (1, 0), "busy: waits")
        #expect(drawn(.queued, running: false) == (0, 1), "the turn ended: on its way")
        #expect(drawn(.queued, running: true) == (1, 0), "a turn started before the handoff: waits again")
        #expect(drawn(.delivering, running: false) == (0, 1), "handed off")
        #expect(drawn(.delivering, running: true) == (0, 1), "pi took it mid-turn")
        #expect(drawn(.delivering, running: true, consumed: [id]) == (0, 0), "pi's own row has it")
    }

    /// The person paused the Project: a queued message says it waits for Resume, and Up next carries the same Paused reason.
    @Test func aMessageHeldByThePersonsPauseSaysItWaitsForResume() {
        let queued = message("later", .queued)
        let held = ProjectHeldMessages.held(messages: [queued], paused: true, consumed: [])
        #expect(held.map(\.note) == ["Sends when the project resumes"])
        #expect(ProjectHeldMessages.upNext(held).paused == "Sends when the project resumes")
        #expect(ProjectHeldMessages.upNext(ProjectHeldMessages.held(messages: [queued], consumed: [])).paused == nil)
    }

    /// Handed off (`delivering`) but pi's own pending row is not here yet: "Sending…" in the transcript, not Up next. Once the
    /// transcript holds the delivery's operation (the native pending row, then the saved message), that row is its one drawing.
    @Test func aHandoffIsSendingUntilTheTranscriptHoldsItsOperation() {
        var sending = message("go", .delivering)
        let delivery = UUID()
        sending.nativeDeliveryID = delivery
        let handedOff = ProjectHeldMessages.held(messages: [sending], blocked: true, consumed: [])
        #expect(ProjectHeldMessages.upNext(handedOff).queue.isEmpty && handedOff.map(\.note) == ["Sending…"])
        for consumed in [delivery, sending.id] {
            let held = ProjectHeldMessages.held(messages: [sending], consumed: [consumed])
            #expect(held.isEmpty, "drawn once, by the transcript")
        }
        var delivered = sending
        delivered.phase = .delivered
        #expect(ProjectHeldMessages.held(messages: [delivered], consumed: []).isEmpty, "delivered is the transcript's")
    }

    /// A cancelled handoff returns to the queue under a new native delivery id. The first attempt went as the message's own id; while
    /// that attempt's stale pending row is still in the transcript, the echo is its one representation. Once the row goes (the host
    /// drops a cancelled send's row), it waits in Up next again under its public identity, and a stale echo of a later cancelled
    /// attempt never hides it once the owner has moved to a newer delivery.
    @Test func aCancelledHandoffIsQueuedAgainUnderItsNewDelivery() {
        var requeued = message("again", .queued)
        let second = UUID()
        requeued.nativeDeliveryID = UUID()
        let echoed = ProjectHeldMessages.held(messages: [requeued], consumed: [requeued.id])
        #expect(echoed.isEmpty, "the first attempt's echo is still the transcript's: drawn once")
        let upNext = ProjectHeldMessages.upNext(ProjectHeldMessages.held(messages: [requeued], blocked: true, consumed: []))
        #expect(upNext.queue.map(\.id) == [requeued.id] && upNext.queue.map(\.state) == [.queued], "keeps its public identity, in its place")
        #expect(ProjectHeldMessages.upNext(ProjectHeldMessages.held(messages: [requeued], blocked: true, consumed: [second])).queue.count == 1,
                "an echo of a delivery id the owner no longer holds consumes nothing")
    }

    /// A remote owner's record reaches the viewer with the descriptors it pushed: image names, no bytes. An older owner's record has no
    /// delivery id and no image list; it is matched by its own id and drawn the same way. Order is the owner's.
    @Test func aRemoteOrOlderOwnersRecordDrawsTheSame() {
        var old = message("from an older owner", .queued)
        old.images = nil
        old.nativeDeliveryID = nil
        let named = message("with a picture", .queued,
                            images: [ProjectInputImage(id: UUID(), mimeType: "image/png", name: nil, byteCount: 5)])
        let held = ProjectHeldMessages.held(messages: [old, named], blocked: true, consumed: [])
        let upNext = ProjectHeldMessages.upNext(held)
        #expect(upNext.queue.map(\.text) == ["from an older owner", "with a picture"])
        #expect(upNext.queue.map { $0.images.map(\.name) } == [[], [nil]], "an unnamed image is still counted")
        #expect(ProjectHeldMessages.held(messages: [old], consumed: [old.id]).isEmpty, "matched by its own id")
    }

    /// What is drawn is the person's words, whether the owner marked them human-submitted (a current owner) or not (a legacy record);
    /// a worker report is filtered by its `source`, never by a missing flag.
    @Test func humanSubmittedDoesNotHideALegacyMessage() {
        var marked = message("marked", .queued)
        marked.humanSubmitted = true
        let legacy = message("legacy", .queued)
        #expect(ProjectHeldMessages.upNext(ProjectHeldMessages.held(messages: [marked, legacy], blocked: true, consumed: [])).queue.map(\.text)
                == ["marked", "legacy"])
    }

    /// Unknown and failed are outcomes, not waiting: they stay in the transcript with their own note (a refusal's detail, never an
    /// unknown's), keep their image count, and are never put back in Up next as if they would still send.
    @Test func undeliveredMessagesStayExplicitInTheTranscript() {
        var failed = message("refused", .failed, images: [ProjectInputImage(id: UUID(), mimeType: "image/png", name: "a.png", byteCount: 1)])
        failed.failureDetail = "No API key"
        var unknown = message("lost", .unknown)
        unknown.failureDetail = "must never show"
        let held = ProjectHeldMessages.held(messages: [message("q", .queued), failed, unknown], blocked: true, consumed: [])
        #expect(ProjectHeldMessages.upNext(held).queue.map(\.text) == ["q"])
        let outcomes = held.filter { !$0.waiting }
        #expect(outcomes.map(\.note) == ["Not delivered. No API key. Send it again to retry.", "Delivery unconfirmed. Send it again to retry."])
        #expect(outcomes.map(\.images.count) == [1, 0])
    }

    /// The owner's images reach the shared stack by name; this Mac has no bytes for them, so the rows draw named chips, no thumbnails.
    @Test func theSharedStackNamesTheOwnersImagesWithoutBytes() {
        let images = [ProjectInputImage(id: UUID(), mimeType: "image/png", name: "plan.png", byteCount: 3),
                      ProjectInputImage(id: UUID(), mimeType: "image/jpeg", byteCount: 3)]
        let first = message("first", .queued, images: images), second = message("second", .queued)
        let upNext = ProjectHeldMessages.upNext(ProjectHeldMessages.held(messages: [first, second], blocked: true, consumed: []))
        let state = QueueStackState()
        state.update(upNext.queue)
        #expect(state.rows.map(\.kind) == [.queued(number: 1), .queued(number: 2)], "numbered in the owner's order")
        #expect(state.rows.first?.attachments.map(\.name) == ["plan.png", "Image"])
        #expect(state.rows.first?.attachments.allSatisfy { $0.thumbnail == nil } == true)
        #expect(state.count == 2 && state.queuedCount == 2)
    }

    /// A worker report is the runtime's own wake-up, never the person's message, so it is in neither place.
    @Test func aWorkerReportIsNeverDrawn() {
        let report = ProjectMessage(id: UUID(), text: "report", phase: .queued,
                                    source: ProjectEventSource(kind: .settled, taskID: ProjectTaskID(), operationID: UUID(), workerAgentID: AgentID(), sessionID: nil))
        #expect(ProjectHeldMessages.held(messages: [report], consumed: []).isEmpty)
    }
}
