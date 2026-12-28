import AppKit
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdTestSupport
import ShepherdUI
import ShepherdViews
import SwiftUI
import Testing
@testable import ShepherdApp

/// The reports dispatched threads send back, as someone reads them: pressed open, shown in full, and followed to their thread and pull request.
@Suite("Work report card", .integrationTimeLimit)
struct WorkReportCardTests {
    @Test func aReportOpensAndItsActionsTakeThePress() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.pressing() }
        }
    }

    @MainActor private static func pressing() async throws {
        AccessibilityNode.enable()
        let thread = AgentID()
        let long = NativeWorkReport(work: 14, title: "Audit settings", status: .finished,
                                    body: (1...60).map { "Paragraph \($0) of the audit." }.joined(separator: "\n\n"),
                                    threadID: thread, pullRequestNumber: 42, clippedSummary: nil)
        let failed = NativeWorkReport(work: 15, title: "Retry uploads", status: .failed, body: "The provider was overloaded.",
                                      threadID: AgentID(), pullRequestNumber: nil, clippedSummary: nil)
        var opened: [String] = []
        let id = thread.rawValue.lowercased()
        let links = SHThreadLinks([SHThreadLink(id: id, title: "Audit", state: .done, location: "This Mac")]) { opened.append($0) }
        let state = NativeWorkReportExpansion()
        let window = OffscreenWindow(size: CGSize(width: 700, height: 700), dark: false,
            VStack { WorkReportCard<HighlightedCodeBlock>(reports: [long, failed], at: 0); Spacer() }
                .environment(\.workReportExpansion, state)
                .environment(\.shThreadLinks, links)
                .environment(\.workReportPullRequests, WorkReportPullRequests(key: 1) { work, number in { opened.append("\(work)#\(number)") } })
                .environment(\._accessibilityReduceMotion, true))
        defer { window.close() }

        let failedRow = "W15, Retry uploads, Failed, The provider was overloaded."
        try await eventuallyOnMain("both rows, spoken in full") {
            window.element("W14, Audit settings, Finished, Paragraph 1 of the audit.") != nil && window.element(failedRow) != nil
        }
        try window.press("W14, Audit settings, Finished, Paragraph 1 of the audit.")
        try await eventuallyOnMain("the long report opens clipped") { window.element("Show full report from W14") != nil }
        #expect(state.open == [long.id])

        // Its clipped words run on under the actions: they must not take the pointer there.
        let action = try #require(window.controls().first { $0.label == "Open W14’s thread" })
        let point = window.window.convertPoint(fromScreen: CGPoint(x: action.frame.midX, y: action.frame.midY))
        let hit = window.host.hitTest(point)
        #expect(!(hit is NSTextView), "the pointer over Open thread reaches \(String(describing: hit))")

        try window.press("Open W14’s thread")
        try window.press("Open pull request 42")
        #expect(opened == [id, "14#42"])
        try window.press("Show full report from W14")
        try await eventuallyOnMain("the whole report") { window.element("Show full report from W14") == nil }

        // The failed one's thread is gone and it has no pull request, so neither is offered.
        state.toggle(long.id)
        try window.press(failedRow)
        try await eventuallyOnMain("the failed report opens") { window.element("Copy W15’s report") != nil }
        #expect(window.element("Open W15’s thread") == nil && window.element("Open pull request 42") == nil)
    }
}
