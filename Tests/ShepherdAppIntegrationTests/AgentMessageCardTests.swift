import AppKit
import ShepherdProtocol
import ShepherdRemote
import ShepherdTestSupport
import ShepherdUI
import ShepherdViews
import SwiftUI
import Testing
@testable import ShepherdApp

/// A message another agent sent, as someone reads it: pressed open, shown in full, and followed to its thread.
@Suite("Agent message card", .integrationTimeLimit)
struct AgentMessageCardTests {
    @Test func aMessageOpensAndItsActionsTakeThePress() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.pressing() }
        }
    }

    @MainActor private static func pressing() async throws {
        AccessibilityNode.enable()
        let long = NativeAgentMessageContent(senderID: "thread-1", senderName: "Ada",
                                             body: (1...60).map { "Paragraph \($0) of the audit." }.joined(separator: "\n\n"))
        let anonymous = NativeAgentMessageContent(senderID: nil, senderName: "", body: "Steer the navigator toward the split you saved.")
        var opened: [String] = []
        let links = SHThreadLinks([SHThreadLink(id: "thread-1", title: "Audit", state: .done, location: "This Mac")]) { opened.append($0) }
        let state = NativeAgentMessageExpansion()
        let window = OffscreenWindow(size: CGSize(width: 700, height: 700), dark: false,
            VStack {
                AgentMessageCard<HighlightedCodeBlock>(id: "m1", content: long, at: nil)
                AgentMessageCard<HighlightedCodeBlock>(id: "m2", content: anonymous, at: nil)
                Spacer()
            }
            .environment(\.agentMessageExpansion, state)
            .environment(\.shThreadLinks, links)
            .environment(\._accessibilityReduceMotion, true))
        defer { window.close() }

        let anonymousRow = "An agent, Steer the navigator toward the split you saved."
        try await eventuallyOnMain("both rows, spoken in full") {
            window.element("Ada, Paragraph 1 of the audit.") != nil && window.element(anonymousRow) != nil
        }
        try window.press("Ada, Paragraph 1 of the audit.")
        try await eventuallyOnMain("the long message opens clipped") { window.element("Show full message from Ada") != nil }
        #expect(state.open == ["m1"])

        // Its clipped words run on under the actions: they must not take the pointer there.
        let action = try #require(window.controls().first { $0.label == "Open Ada’s thread" })
        let point = window.window.convertPoint(fromScreen: CGPoint(x: action.frame.midX, y: action.frame.midY))
        let hit = window.host.hitTest(point)
        #expect(!(hit is NSTextView), "the pointer over Open thread reaches \(String(describing: hit))")

        try window.press("Open Ada’s thread")
        #expect(opened == ["thread-1"])
        try window.press("Show full message from Ada")
        try await eventuallyOnMain("the whole message") { window.element("Show full message from Ada") == nil }

        // No sender thread, so no Open thread is offered; the words still copy.
        state.toggle("m1")
        try window.press(anonymousRow)
        try await eventuallyOnMain("the anonymous message opens") { window.element("Copy An agent’s message") != nil }
        #expect(window.element("Open An agent’s thread") == nil)
    }
}
