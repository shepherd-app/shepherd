import AppKit
import Foundation
import ShepherdProtocol
import ShepherdRemote
import ShepherdTestSupport
import ShepherdUI
import SwiftUI
import Testing
@testable import ShepherdApp

/// Steer now on the first queued row at rest (decided by the user, 2026-10-01): a labelled button
/// that is there while pi works, pressed the way VoiceOver presses (`ControlPress`) and never with
/// a posted event. SwiftUI draws the accessibility tree only for a process an assistive client is
/// attached to, so each scenario runs in a process of its own.
///
/// The Mac's rows are one accessibility element each (their controls are the element's actions), so
/// the button itself is pressed on the component, where it is a control of its own, and what a row
/// of the real stack reaches is pressed through its action menu.
@Suite("Steer now at rest", .integrationTimeLimit)
struct QueueSteerNowTests {
    @Test func theLabelledButtonIsPressedAtRestAndHoveringAddsEditAndDelete() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.pressingTheButton() }
        }
    }

    @Test func aRowOfTheStackSteersTheHostInByItsOwnMessage() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.steeringFromTheStack() }
        }
    }

    @Test func aReviewedRowOpensItsRemoteAttachmentThenRetriesLocallyDuringARun() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.retryingReviewedAttachmentFromTheStack() }
        }
    }

    @Test func aTextOnlyReviewedRowOffersRetryOnlyOnItsLocalHost() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.retryingReviewedTextOnlyRowOnItsLocalHost() }
        }
    }

    @Test func aRemoteReviewedRowHasNoInspectionOrMutationControls() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.remoteReviewedRowHasNoInspectionOrMutationControls() }
        }
    }

    @MainActor
    private final class Log {
        var steered = 0
        var edited = 0
        var deleted = 0
    }

    private static let text = "Also cover partial refunds in the tests."

    @MainActor
    private static func row(_ log: Log, hovering: Bool, labelled: Bool, running: Bool = true) -> some View {
        SHQueueRow(text, kind: .queued(number: 1), hovering: hovering, actions: SHQueueRowActions(
            steer: { log.steered += 1 }, steerLabel: NativeQueueStack.steerLabel(running: running), steerShortcut: "⌘↩",
            steerHelp: running ? NativeSendChoice.steerNowHelp : "Send this now", steerLabelled: labelled,
            edit: { log.edited += 1 }, delete: { log.deleted += 1 }, deleteShortcut: "⌫"))
            .frame(width: 520)
            .background(Color.sh.bgRaised)
    }

    /// At rest the button is a control with the words Steer now, and pressing it steers. Hovering adds Edit
    /// and Delete, each reaching its own action; a row that is not the first draws no button at rest, and an
    /// idle row's is Send now.
    @MainActor
    static func pressingTheButton() async throws {
        AccessibilityNode.enable()
        let log = Log()
        let window = OffscreenWindow(size: CGSize(width: 520, height: 40), dark: false, row(log, hovering: false, labelled: true))
        defer { window.close() }

        let atRest = window.controls()
        #expect(atRest.contains { $0.label == "Steer now" }, "Steer now is drawn without the pointer: \(atRest)")
        #expect(!atRest.contains { $0.label == "Edit" || $0.label == "Delete" }, "Edit and Delete wait for the pointer: \(atRest)")
        #expect(atRest.contains { $0.label == text }, "the text is the row's Edit button: \(atRest)")

        try window.press("Steer now")
        #expect(log.steered == 1, "pressing it steers")

        window.show(row(log, hovering: true, labelled: true))
        let hovered = window.controls()
        let labels = hovered.compactMap(\.label)
        #expect(labels.contains("Steer now") && labels.contains("Edit") && labels.contains("Delete"), "hovered: \(labels)")

        try window.press("Delete")
        try window.press("Edit")
        try window.press("Steer now")
        #expect(log.steered == 2 && log.edited == 1 && log.deleted == 1, "each control reached its own action")

        // Any other row keeps the hover icons only.
        window.show(row(log, hovering: false, labelled: false))
        #expect(!window.controls().contains { $0.label == "Steer now" }, "a row that is not the first draws no button at rest")
        window.show(row(log, hovering: false, labelled: false, running: false))
        #expect(!window.controls().contains { $0.label == "Send now" || $0.label == "Steer now" }, "an idle row draws none at rest")
        window.show(row(log, hovering: true, labelled: false, running: false))
        try window.press("Send now")
        #expect(log.steered == 3, "idle, hovered, its Steer now is Send now")
    }

    /// Through the real stack, the first queued row's action menu (what VoiceOver offers in place of
    /// the hover buttons) and any other row's each ask the host to interrupt for that message alone.
    @MainActor
    static func steeringFromTheStack() async throws {
        AccessibilityNode.enable()
        let thread = QueueThread(queue: QueueFixture.messages(["Also cover partial refunds in the tests.", "Use table-driven tests, like ledger_test.go.",
                                                              "Then open a draft PR."]), interrupts: true)
        defer { thread.close() }
        try await thread.waitUntilReady()
        let ids = thread.host.queue.map(\.id)

        let first = ControlPress.actions(onLabelContaining: "Queued 1 of 3", under: thread.window.host)
        #expect(Set(first) == ["Steer now", "Edit", "Delete", "Move up", "Move down"], "a queued row's actions: \(first)")
        try ControlPress.perform("Steer now", onLabelContaining: "Queued 1 of 3", under: thread.window.host)
        try await eventuallyOnMain("the host to be asked to interrupt for the first message") {
            thread.host.actions.contains(.interrupt(ids: [ids[0]]))
        }
        try await thread.settle()
        #expect(thread.host.sends.isEmpty, "Steer now sent nothing new: it moved a queued message")
    }

    /// The real Mac row fetches an attachment that this client did not send, opens it through the
    /// local image viewer route, then uses the explicit Retry action while pi is running. It never
    /// goes through the row's generic Steer/Interrupt action.
    @MainActor
    static func retryingReviewedAttachmentFromTheStack() async throws {
        AccessibilityNode.enable()
        let operation = UUID()
        let token = String(repeating: "a", count: 64)
        let image = NSBitmapImageRep(data: NSImage(size: NSSize(width: 8, height: 8), flipped: false) { rect in
            NSColor.systemTeal.setFill(); rect.fill(); return true
        }.tiffRepresentation!)!.representation(using: .png, properties: [:])!
        let message = NativeQueuedMessage(id: operation, text: "review this remote attachment",
            images: [NativeQueuedImage(mimeType: "image/png", name: "remote.png")],
            sentAt: 0, localReviewToken: token)
        let thread = QueueThread(queue: [message], interrupts: true, allowsLocalFiles: true, queuedImageBytes: [operation: [image]])
        defer { thread.close() }
        try await thread.waitUntilReady()
        #expect(!thread.state.canRetryLocalReview(message), "an attachment must be opened before Retry is enabled")
        let actions = ControlPress.actions(onLabelContaining: "Queued 1 of 1", under: thread.window.host)
        #expect(Set(actions) == ["Retry", "Edit", "Delete", "Move up", "Move down", "Open remote.png"],
                "the owning Mac keeps inspection, edit, delete, reorder, and explicit Retry: \(actions)")

        try ControlPress.perform("Open remote.png", onLabelContaining: "Queued 1 of 1", under: thread.window.host)
        try await eventuallyOnMain("the remote attachment to load and be opened") {
            thread.state.canRetryLocalReview(thread.host.queue[0])
        }
        try ControlPress.perform("Retry", onLabelContaining: "Queued 1 of 1", under: thread.window.host)
        try await eventuallyOnMain("one token-bound local Retry request") {
            thread.host.actions.contains { if case .retryReviewed(let id, let supplied) = $0 { id == operation && supplied == token } else { false } }
        }
        #expect(thread.host.actions.filter { if case .retryReviewed(let id, let supplied) = $0 { id == operation && supplied == token } else { false } }.count == 1)
        #expect(!thread.host.actions.contains { if case .sendNow = $0 { true } else { false } })
        #expect(!thread.host.actions.contains { if case .interrupt = $0 { true } else { false } })
        #expect(!thread.host.actions.contains { if case .steer = $0 { true } else { false } })
    }

    /// Text-only review rows need no attachment reads, but Retry still belongs only to the owning Mac.
    @MainActor
    static func retryingReviewedTextOnlyRowOnItsLocalHost() async throws {
        AccessibilityNode.enable()
        let operation = UUID()
        let token = String(repeating: "b", count: 64)
        let message = NativeQueuedMessage(id: operation, text: "review this text", sentAt: 0, localReviewToken: token)

        let local = QueueThread(queue: [message], allowsLocalFiles: true)
        defer { local.close() }
        try await local.waitUntilReady()
        #expect(local.state.canRetryLocalReview(message), "text-only review needs no image inspection")
        let localActions = ControlPress.actions(onLabelContaining: "Queued 1 of 1", under: local.window.host)
        #expect(localActions.contains("Retry") && !localActions.contains("Steer now"), "the owning Mac offers local Retry")
        try ControlPress.perform("Retry", onLabelContaining: "Queued 1 of 1", under: local.window.host)
        try await eventuallyOnMain("one explicit Retry for the text-only row") {
            local.host.actions.contains { if case .retryReviewed(let id, let supplied) = $0 { id == operation && supplied == token } else { false } }
        }
        #expect(local.host.actions.filter {
            if case .retryReviewed(let id, let supplied) = $0 { id == operation && supplied == token } else { false }
        }.count == 1)

        let remote = QueueThread(queue: [message], allowsLocalFiles: false)
        defer { remote.close() }
        try await remote.waitUntilReady()
        let remoteActions = ControlPress.actions(onLabelContaining: "Queued 1 of 1", under: remote.window.host)
        #expect(remoteActions.isEmpty, "a remote host view exposes no reviewed row actions: \(remoteActions)")
    }

    @MainActor
    static func remoteReviewedRowHasNoInspectionOrMutationControls() async throws {
        AccessibilityNode.enable()
        let reviewedID = UUID()
        let token = String(repeating: "c", count: 64)
        let reviewed = NativeQueuedMessage(id: reviewedID, text: "held remote attachment",
            images: [NativeQueuedImage(mimeType: "image/png", name: "remote.png")],
            sentAt: 0, localReviewToken: token)
        let normal = NativeQueuedMessage(id: UUID(), text: "ordinary queued message", sentAt: 0)
        let thread = QueueThread(queue: [reviewed, normal], allowsLocalFiles: false)
        defer { thread.close() }
        try await thread.waitUntilReady()

        let reviewedActions = ControlPress.actions(onLabelContaining: "Queued 1 of 2", under: thread.window.host)
        #expect(reviewedActions.isEmpty, "a remote held row has no accessibility open, edit, delete, move, or retry: \(reviewedActions)")
        let normalActions = ControlPress.actions(onLabelContaining: "Queued 2 of 2", under: thread.window.host)
        #expect(Set(normalActions) == ["Steer now", "Edit", "Delete", "Move up", "Move down"],
                "ordinary queue controls remain available: \(normalActions)")

        thread.state.delete(reviewedID, store: thread.store)
        thread.state.edit(reviewedID, store: thread.store)
        #expect(!thread.state.move(reviewedID, by: 1, store: thread.store))
        thread.state.clear(store: thread.store)
        #expect(thread.state.rows.map(\.id) == [reviewedID.uuidString, normal.id.uuidString],
                "the remote held row and ordinary rows remain visible; Clear cannot remove the held row optimistically")
        #expect(thread.host.actions.isEmpty, "remote held-row interactions are not sent to the host")

    }
}
