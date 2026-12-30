import AppKit
import ShepherdProtocol
import ShepherdRemote
import ShepherdTestSupport
import ShepherdUI
import ShepherdViews
import SwiftUI
import Testing
@testable import ShepherdApp

/// Messages other agents sent, as someone reads them: grouped, pressed open, shown in full, and followed to their threads.
@Suite("Agent message card", .integrationTimeLimit)
struct AgentMessageCardTests {
    @Test func groupedMessagesOpenAndTheirActionsTakeThePress() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.pressing() }
        }
    }

    static let goneNote = "Its thread was closed, so it can’t be opened."

    /// Plain text exposes its string as its accessibility value, not its label.
    @MainActor private static func text(_ value: String, in window: OffscreenWindow) -> AccessibilityNode? {
        window.elements().first { $0.value == value }
    }

    @MainActor private static func pressing() async throws {
        AccessibilityNode.enable()
        let steer = NativeAgentMessageItem(id: "m1", content: NativeAgentMessageContent(
            senderID: "thread-1", senderName: "Release planner",
            body: (1...60).map { "Paragraph \($0) of the hold." }.joined(separator: "\n\n"), kind: .steer, reference: "W521"))
        let note = NativeAgentMessageItem(id: "m2", content: NativeAgentMessageContent(
            senderID: "thread-gone", senderName: "Migration prober",
            body: "The nightly migration leaves four test threads behind; it is safe to re-run.", reference: "W524"))
        let gone = NativeAgentMessageItem(id: "m3", content: NativeAgentMessageContent(
            senderID: nil, senderName: "Link checker", body: "", kind: .gone, reference: "W522"))
        var opened: [String] = []
        let links = SHThreadLinks([SHThreadLink(id: "thread-1", title: "Release", state: .done, location: "This Mac")]) { opened.append($0) }
        let state = NativeAgentMessageExpansion()
        let window = OffscreenWindow(size: CGSize(width: 700, height: 700), dark: false,
            VStack {
                AgentMessageCard<HighlightedCodeBlock>(messages: [steer, note], at: nil)
                AgentMessageCard<HighlightedCodeBlock>(messages: [gone], at: nil)
                Spacer()
            }
            .environment(\.agentMessageExpansion, state)
            .environment(\.shThreadLinks, links)
            .environment(\._accessibilityReduceMotion, true))
        defer { window.close() }

        // Adjacent messages group under one head; each row reads in full.
        let steerRow = "W521, Release planner, Steer, Paragraph 1 of the hold."
        let noteRow = "W524, Migration prober, Message, The nightly migration leaves four test threads behind; it is safe to re-run."
        let goneRow = "W522, Link checker, Unavailable, Its thread closed before the summary arrived."
        try await eventuallyOnMain("the group and its rows, spoken in full") {
            window.element("2 messages from other agents") != nil && window.element(steerRow) != nil
                && window.element(noteRow) != nil && window.element(goneRow) != nil
        }
        try window.press(steerRow)
        try await eventuallyOnMain("the long steer opens clipped") { window.element("Show full message from Release planner") != nil }
        #expect(state.open == ["m1"])

        // Its clipped words run on under the actions: they must not take the pointer there.
        let action = try #require(window.controls().first { $0.label == "Open Release planner’s thread" })
        let point = window.window.convertPoint(fromScreen: CGPoint(x: action.frame.midX, y: action.frame.midY))
        let hit = window.host.hitTest(point)
        #expect(!(hit is NSTextView), "the pointer over Open thread reaches \(String(describing: hit))")

        try window.press("Open Release planner’s thread")
        #expect(opened == ["thread-1"])
        try window.press("Show full message from Release planner")
        try await eventuallyOnMain("the whole message") { window.element("Show full message from Release planner") == nil }

        // No sender thread, so no Open thread is offered; the words themselves still show.
        state.toggle("m1")
        try window.press(noteRow)
        try await eventuallyOnMain("the note opens") {
            window.element("W524, Migration prober, Message") != nil
                && window.element("Open Migration prober’s thread") == nil
                && Self.text(Self.goneNote, in: window) == nil
        }

        // A closed thread reads as what happened to it, with no thread to open.
        try window.press(goneRow)
        try await eventuallyOnMain("the gone row opens") { window.element("W522, Link checker, Unavailable") != nil }
        try await eventuallyOnMain("the gone note shows") { Self.text(Self.goneNote, in: window) != nil }
        #expect(window.element("Open Link checker’s thread") == nil)
        #expect(window.element("Show full message from Link checker") == nil)
        #expect(window.controls().first { $0.label?.localizedCaseInsensitiveContains("copy") == true } == nil, "the card offers no Copy")
    }
}
