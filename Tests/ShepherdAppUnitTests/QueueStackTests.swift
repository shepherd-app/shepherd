import Foundation
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI
import SwiftUI
import Testing
@testable import ShepherdApp

/// "Up next": how the stack lays out the host's queue, where a dragged message lands, which
/// keys a focused message answers, and how a draft goes while pi works.
@Suite("Queue stack")
@MainActor
struct QueueStackTests {
    static func message(_ text: String, _ state: NativeQueuedMessage.State = .queued, id: Int) -> NativeQueuedMessage {
        NativeQueuedMessage(id: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", id))!, text: text, sentAt: 0, state: state)
    }

    static let a = message("A", id: 1), b = message("B", id: 2), c = message("C", id: 3), d = message("D", id: 4)
    static let steering = message("S", .steering, id: 9)

    static func undo(_ message: NativeQueuedMessage, at index: Int) -> QueueStackLayout.Undo {
        QueueStackLayout.Undo(id: message.id.uuidString, messages: [message], index: index, cleared: false)
    }

    // MARK: Rows

    /// The number is the order, not a count: steering messages come first and are not numbered.
    @Test func queuedMessagesAreNumberedInTheOrderTheyGoAfterSteeringOnes() {
        let rows = QueueStackLayout.rows(queue: [Self.steering, Self.a, Self.b], undo: [])
        #expect(rows.map(\.kind) == [.steering, .queued(number: 1), .queued(number: 2)])
        #expect(rows.map(\.id) == [Self.steering, Self.a, Self.b].map(\.id.uuidString))
    }

    /// Up to three rows show them all; past that the first two and "Show N more" (steering
    /// rows count), and expanded every row with "Show fewer".
    @Test(arguments: [
        (3, false, [QueueRowModel.Kind.steering, .queued(number: 1), .queued(number: 2)]),
        (4, false, [.steering, .queued(number: 1), .more(hidden: 2, expanded: false)]),
        (4, true, [.steering, .queued(number: 1), .queued(number: 2), .queued(number: 3), .more(hidden: 0, expanded: true)]),
    ])
    func aLongStackShowsItsFirstTwoRows(messages: Int, expanded: Bool, kinds: [QueueRowModel.Kind]) {
        let queue = Array([Self.steering, Self.a, Self.b, Self.c].prefix(messages))
        #expect(QueueStackLayout.rows(queue: queue, undo: [], expanded: expanded).map(\.kind) == kinds)
    }

    /// An editor opened on a message the long stack hides (↑ on the last one) shows every row.
    @Test func anEditorBelowTheFoldExpandsTheStack() {
        let rows = QueueStackLayout.rows(queue: [Self.a, Self.b, Self.c, Self.d], undo: [], editing: Self.d.id)
        #expect(rows.map(\.kind) == [.queued(number: 1), .queued(number: 2), .queued(number: 3), .editing(number: 4),
                                     .more(hidden: 0, expanded: true)])
    }

    /// A deleted message's Undo row stands where it was, its id the message's (so the two
    /// cross-fade in place), and numbering skips it at once.
    @Test func aDeletedMessagesUndoRowKeepsItsPlace() {
        let rows = QueueStackLayout.rows(queue: [Self.a, Self.c], undo: [Self.undo(Self.b, at: 1)])
        #expect(rows.map(\.kind) == [.queued(number: 1), .deleted("B"), .queued(number: 2)])
        #expect(rows[1].id == Self.b.id.uuidString)
    }

    /// Clearing leaves one row for all of it, at the head of the queued messages.
    @Test func aClearedQueueLeavesOneUndoRowAtItsHead() {
        let cleared = QueueStackLayout.Undo(id: "cleared:1", messages: [Self.a, Self.b], index: 0, cleared: true)
        let rows = QueueStackLayout.rows(queue: [Self.steering], undo: [cleared])
        #expect(rows.map(\.kind) == [.steering, .cleared(2)])
    }

    /// Undo rows past the last queued message follow it, in the order they were made.
    @Test func undoRowsPastTheEndFollowInOrder() {
        let rows = QueueStackLayout.rows(queue: [Self.a], undo: [Self.undo(Self.c, at: 2), Self.undo(Self.b, at: 1)])
        #expect(rows.map(\.kind) == [.queued(number: 1), .deleted("B"), .deleted("C")])
    }

    /// A message back in the queue (another Mac's Undo, a refused delete) takes its Undo row's place.
    @Test func aMessageBackInTheQueueHidesItsUndoRow() {
        let rows = QueueStackLayout.rows(queue: [Self.a, Self.b], undo: [Self.undo(Self.b, at: 1)])
        #expect(rows.map(\.kind) == [.queued(number: 1), .queued(number: 2)])
    }

    @Test func remoteReviewRowsCannotBeEditedMovedDeletedOrClearedOptimistically() {
        let reviewed = NativeQueuedMessage(id: UUID(), text: "held for local review", sentAt: 0,
                                           localReviewToken: String(repeating: "a", count: 64))
        let state = QueueStackState()
        state.update([Self.a, reviewed])
        let store = NativeThreadStore()

        state.edit(reviewed.id, store: store)
        #expect(state.editing == nil)
        #expect(!state.editLast(store: store))
        #expect(!state.move(reviewed.id, by: -1, store: store))
        #expect(state.handle(.delete, on: reviewed.id.uuidString, running: true, store: store) == .row(reviewed.id.uuidString))
        state.delete(reviewed.id, store: store)
        state.clear(store: store)
        state.drag(reviewed.id.uuidString, by: -SHQueueMetrics.rowHeight)

        #expect(state.rows.map(\.id) == [Self.a.id.uuidString, reviewed.id.uuidString])
        #expect(state.undo.isEmpty)
        #expect(state.dragging == nil)
    }

    @Test func aRemotePauseDirectsReviewToTheOwningMac() {
        #expect(QueueStackState.pausedReason(paused: true, notice: "A message needs review on this Mac.", hasRemoteReview: true)
                == "Review held messages on the owning Mac.")
        #expect(QueueStackState.pausedReason(paused: false, notice: nil, hasRemoteReview: true) == nil)
        #expect(QueueStackState.pausedReason(paused: true, notice: "Queue stopped", hasRemoteReview: false) == "Queue stopped")
    }

    /// Ordinary, held-review and report rows together: the ordinary row keeps its controls, the
    /// remote review row keeps none, and the report stays read-only, on either host.
    @Test func mixedOrdinaryReviewAndReportRowsKeepTheirOwnControls() {
        let reviewed = NativeQueuedMessage(id: UUID(), text: "held for local review", sentAt: 0,
                                           localReviewToken: String(repeating: "d", count: 64))
        var reported = Self.message("R", id: 6)
        reported.workReportBatch = NativeWorkReportBatch(prompt: "R", reports: [(0, NativeWorkReport(work: 2, title: "Docs",
            status: .finished, body: "R", threadID: nil, pullRequestNumber: nil, clippedSummary: nil))])
        let state = QueueStackState()
        state.update([Self.a, reviewed, reported])
        let store = NativeThreadStore()

        #expect(state.hasSteerableQueued && state.hasReviewedQueued)
        #expect(state.canRetryLocalReview(reviewed), "text-only review needs no image inspection")
        #expect(!state.canRetryLocalReview(Self.a), "an ordinary row never offers Retry")

        // A remote client: the review row takes no edit, move, delete, clear, drag or key control,
        // while the ordinary row still edits and the report never does.
        state.edit(reviewed.id, store: store)
        #expect(state.editing == nil)
        #expect(!state.move(reviewed.id, by: 1, store: store))
        #expect(state.handle(.edit, on: reviewed.id.uuidString, running: true, store: store) == .row(reviewed.id.uuidString))
        state.delete(reviewed.id, store: store)
        state.clear(store: store)
        state.drag(reviewed.id.uuidString, by: -SHQueueMetrics.rowHeight)
        state.edit(reported.id, store: store)
        #expect(state.editing == nil, "reports stay read-only")
        state.edit(Self.a.id, store: store)
        #expect(state.editing == Self.a.id, "ordinary rows keep their editor")
        state.cancelEdit(store: store)
        state.steer([reviewed.id], running: true, store: store)
        #expect(state.rows.map(\.id) == [Self.a.id.uuidString, reviewed.id.uuidString, reported.id.uuidString])
        #expect(state.undo.isEmpty && state.dragging == nil)

        // The owning Mac edits the review row, and only an opened attachment enables its Retry.
        state.edit(reviewed.id, store: store, allowsLocalReview: true)
        #expect(state.editing == reviewed.id)
        state.cancelEdit(store: store)
        let pictured = NativeQueuedMessage(id: UUID(), text: "held with a picture",
            images: [NativeQueuedImage(mimeType: "image/png", name: "remote.png")],
            sentAt: 0, localReviewToken: String(repeating: "e", count: 64))
        let pictureID = NativeThreadImages.localReviewID(operation: pictured.id, token: String(repeating: "e", count: 64), index: 0)
        #expect(!state.canRetryLocalReview(pictured))
        state.reviewedLocalAttachment(pictureID)
        #expect(state.canRetryLocalReview(pictured))
    }

    // MARK: Drops

    /// Past the middle of a neighbour a dragged message takes its side; short of it, it stays.
    @Test(arguments: [
        // [A, B, C]: C up past B lands second; a nudge stays; A down past the end lands last.
        // Translations are in rows, so a change to the row height moves the drag with it.
        ("C", -1.5, QueueStackLayout.Drop(boundary: 1, index: 1)),
        ("C", -0.3, nil),
        ("C", -0.9, nil),
        ("B", 0.9, nil),
        ("B", 1.5, QueueStackLayout.Drop(boundary: 3, index: 2)),
        ("A", 9.0, QueueStackLayout.Drop(boundary: 3, index: 2)),
        ("C", -9.0, QueueStackLayout.Drop(boundary: 0, index: 0)),
    ] as [(String, Double, QueueStackLayout.Drop?)])
    func aDraggedMessageLandsPastTheMiddleOfItsNeighbour(text: String, rows moved: Double, drop: QueueStackLayout.Drop?) {
        let translation = moved * SHQueueMetrics.rowHeight
        let queue = [Self.a, Self.b, Self.c]
        let rows = QueueStackLayout.rows(queue: queue, undo: [])
        let id = queue.first { $0.text == text }!.id.uuidString
        #expect(QueueStackLayout.drop(rows: rows, moving: id, translation: translation) == drop)
    }

    /// Nothing drops above a steering message, and a steering message does not move.
    @Test func steeringMessagesStayAtTheTop() {
        let rows = QueueStackLayout.rows(queue: [Self.steering, Self.a, Self.b], undo: [])
        #expect(QueueStackLayout.drop(rows: rows, moving: Self.b.id.uuidString, translation: -400) == .init(boundary: 1, index: 0))
        #expect(QueueStackLayout.drop(rows: rows, moving: Self.steering.id.uuidString, translation: 200) == nil)
    }

    /// A lifted message follows the pointer, but floats no further than half a row past the
    /// stack's first and last rows; where it lands still follows the pointer.
    @Test(arguments: [(-400, -2.5 * SHQueueMetrics.rowHeight), (400, 0.5 * SHQueueMetrics.rowHeight), (-30, -30)] as [(CGFloat, CGFloat)])
    func aLiftedMessageStaysWithinHalfARowOfTheStack(translation: CGFloat, lift: CGFloat) {
        let state = QueueStackState()
        state.update([Self.a, Self.b, Self.c])
        state.drag(Self.c.id.uuidString, by: translation)
        #expect(state.translation == lift)
        if translation < -2.5 * SHQueueMetrics.rowHeight { #expect(state.drop == .init(boundary: 0, index: 0)) }
    }

    /// ↑ passes over a thread's report to the last message the person wrote, and no other way opens one.
    @Test func aReportNeverOpensInTheEditor() {
        let report = NativeWorkReport(work: 1, title: "Docs", status: .finished, body: "R", threadID: nil, pullRequestNumber: nil, clippedSummary: nil)
        var waiting = Self.message("R", id: 5)
        waiting.workReportBatch = NativeWorkReportBatch(prompt: "R", reports: [(0, report)])
        let state = QueueStackState(), store = NativeThreadStore()
        state.update([waiting])
        #expect(!state.editLast(store: store))
        state.edit(waiting.id, store: store)
        #expect(state.editing == nil && state.draft.isEmpty)
        state.update([Self.a, waiting])
        #expect(state.editLast(store: store) && state.editing == Self.a.id && state.draft == "A")
    }

    /// Undo rows are slots a drag passes, not places in the order.
    @Test func undoRowsAreNotCountedInTheOrder() {
        let rows = QueueStackLayout.rows(queue: [Self.a, Self.c], undo: [Self.undo(Self.b, at: 1)])
        // [A, Deleted B, C]: C up past the Undo row lands after A, second in the order.
        #expect(QueueStackLayout.drop(rows: rows, moving: Self.c.id.uuidString, translation: -1.5 * SHQueueMetrics.rowHeight) == .init(boundary: 1, index: 1))
    }

    @Test func queuedWorkerReportsCannotRunInSubagent() {
        let report = NativeWorkReport(work: 1, title: "Docs", status: .finished, body: "R",
                                      threadID: nil, pullRequestNumber: nil, clippedSummary: nil)
        var waiting = Self.message("R", id: 5)
        waiting.workReportBatch = NativeWorkReportBatch(prompt: "R", reports: [(0, report)])
        let paste = Self.message("R", id: 6)
        let rows = QueueStackLayout.rows(queue: [Self.steering, waiting, paste], undo: [])
        #expect(rows.map { $0.message?.canRunInSubagent } == [false, false, true])
    }

    // MARK: Keys

    static let alternate = KeyChord(key: "return", command: true)

    /// The keys a focused message answers (Queue & steer boards, "Keyboard").
    @Test(arguments: [
        (KeyEquivalent.upArrow, EventModifiers(), QueueRowKey.previous),
        (.downArrow, [], .next),
        (.upArrow, .option, .moveUp),
        (.downArrow, .option, .moveDown),
        (.delete, [], .delete),
        (.deleteForward, [], .delete),
        (.return, [], .edit),
        (.return, .command, .steer),
        (.escape, [], .leave),
        (.tab, [], .leave),
    ] as [(KeyEquivalent, EventModifiers, QueueRowKey)])
    func aFocusedMessageAnswersItsKeys(key: KeyEquivalent, modifiers: EventModifiers, expected: QueueRowKey) {
        #expect(QueueRowKey(key: key, modifiers: modifiers, alternateSend: Self.alternate) == expected)
    }

    @Test func otherKeysPassThrough() {
        #expect(QueueRowKey(key: "a", modifiers: [], alternateSend: Self.alternate) == nil)
        #expect(QueueRowKey(key: .upArrow, modifiers: .command, alternateSend: Self.alternate) == nil)
        #expect(QueueRowKey(key: .return, modifiers: .shift, alternateSend: Self.alternate) == nil)
    }

    /// A rebound alternate send steers a focused message instead of ⌘↩.
    @Test func aReboundAlternateSendSteers() {
        let rebound = KeyChord(key: "j", command: true, option: true)
        #expect(QueueRowKey(key: "j", modifiers: [.command, .option], alternateSend: rebound) == .steer)
        #expect(QueueRowKey(key: .return, modifiers: .command, alternateSend: rebound) == nil)
    }

    // MARK: Sending

    /// ↩ queues while pi works, and ⌘↩ steers now (stops pi and sends). Nothing steers at the
    /// next step.
    @Test(arguments: [
        (ComposerSendKey.primary, NativeThreadDelivery.followUp),
        (.alternate, .interrupt),
    ])
    func returnQueuesAndTheAlternateSendSteersNow(key: ComposerSendKey, delivery: NativeThreadDelivery) {
        #expect(key.delivery == delivery)
    }

    /// The Send menu stands beside the card only where the thread has room for it and its
    /// margin; else it opens above the card.
    @Test(arguments: [(0, false), (SHQueueMetrics.sendMenuWidth + 15, false), (SHQueueMetrics.sendMenuWidth + 16, true), (400, true)] as [(CGFloat, Bool)])
    func theSendMenuGoesBesideTheCardOnlyWhenItFits(room: CGFloat, beside: Bool) {
        #expect(Composer.sendMenuBeside(room: room) == beside)
    }

    /// The Send menu lists two ways, the gentlest first: wait for the turn to end on ↩, steer now
    /// on ⌘↩ (or the rebound chord). There is no row for steering at the next step.
    @Test func theSendMenuOffersWaitingOnReturnAndSteerNowOnTheAlternate() {
        let options = Composer.sendOptions(send: "↩", alternate: "⌘↩")
        #expect(options.map(\.id) == ["wait", "now"])
        #expect(options.map(\.title) == ["Wait for the turn to end", "Steer now"])
        #expect(options.map(\.shortcut) == ["↩", "⌘↩"])
        #expect(options.allSatisfy { !$0.detail.isEmpty })

        let rebound = Composer.sendOptions(send: "↩", alternate: "⌥⌘S")
        #expect(rebound.map(\.shortcut) == ["↩", "⌥⌘S"])
    }

    /// Choosing a row sends the way the row says: waiting is a follow-up, Steer now an interrupt,
    /// and neither is the next-step steer.
    @Test func everyMenuRowSendsItsOwnDelivery() {
        let options = Composer.sendOptions(send: "↩", alternate: "⌘↩")
        #expect(options.compactMap { NativeSendChoice(rawValue: $0.id)?.delivery } == [.followUp, .interrupt])
    }


    /// Esc closes a menu, then the command list, and only then stops pi.
    @Test(arguments: [
        (true, true, true, ComposerEscape.closeMenu),
        (false, true, true, .dismissCommands),
        (false, false, true, .stop),
        (false, false, false, .pass),
    ])
    func escapeClosesWhatIsOpenBeforeItStopsPi(menu: Bool, commands: Bool, canStop: Bool, expected: ComposerEscape) {
        #expect(ComposerEscape(menuOpen: menu, commandsOpen: commands, canStop: canStop) == expected)
    }
}
