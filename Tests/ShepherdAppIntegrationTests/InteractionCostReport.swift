import AppKit
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdTestSupport
import ShepherdUI
import SwiftUI
import Testing
@testable import ShepherdApp

/// What the interactions a person notices cost the main thread: a streamed chunk in a long thread and in a Project's
/// conversation, switching to a long thread, typing while a reply streams, and ⌘F over a long thread. Printed as
/// `PERF | … | … | …` with the body counts each one ran; the budgets that hold on any machine are counts in
/// `ListPerformanceTests`.
///
///     SHEPHERD_PERF_REPORT=1 scripts/check.py ShepherdAppIntegrationTests InteractionCostReport
@Suite("Interaction cost report", .mainActorExclusive,
       .enabled(if: ProcessInfo.processInfo.environment["SHEPHERD_PERF_REPORT"] != nil))
@MainActor
struct InteractionCostReport {
    private let report = PerfReport()

    /// Main-thread CPU for each of `count` runs of `step`, settling the window after each, and what they counted together.
    private func measure(_ window: OffscreenWindow, _ count: Int, _ step: (Int) async throws -> Void) async rethrows -> (median: Double, worst: Double, counts: [String: Int]) {
        var costs: [Double] = []
        SHRenderProbe.start()
        for index in 0..<count {
            let start = ListPerf.threadCPU()
            try await step(index)
            ListPerf.settle(window)
            costs.append(ListPerf.threadCPU() - start)
        }
        let counts = SHRenderProbe.stop()
        return (MainThreadCPU.median(costs), costs.max() ?? 0, counts)
    }

    private func add(_ list: String, _ metric: String, _ result: (median: Double, worst: Double, counts: [String: Int])) {
        report.add(list, "\(metric): main-thread CPU median · worst", String(format: "%.2f ms · %.2f ms", result.median, result.worst))
        report.add(list, "\(metric): bodies", counts: result.counts)
    }

    private static func streamed(_ snapshot: NativeThreadSnapshot, _ index: Int) -> NativeThreadSnapshot {
        var next = snapshot
        next.revision += UInt64(index + 1)
        next.running = true
        next.provisional = [ThreadFixture.streaming("Streaming" + String(repeating: " more words", count: (index + 1) * 4))]
        return next
    }

    @Test func aLongThread() async throws {
        let label = "thread (300 turns)"
        let thread = FakeThread(ThreadFixture.snapshot(ThreadFixture.history(600)), header: true, deckHosting: true)
        defer { thread.close() }
        try await thread.waitUntilReady()
        try await Task.sleep(for: RenderCostReport.atRest)
        let base = thread.snapshot
        add(label, "streamed chunk", try await measure(thread.window, 20) { await thread.serve(Self.streamed(base, $0)) })
        var finished = base
        finished.revision += 100
        await thread.serve(finished)
        ListPerf.settle(thread.window)
        try await Task.sleep(for: RenderCostReport.atRest)
        ListPerf.settle(thread.window)
        // The flip and the layout it causes, as switching agents does; the pull a shown thread makes lands after.
        add(label, "switch away and back", try await measure(thread.window, 10) { index in
            thread.visibility.active = !index.isMultiple(of: 2)
            thread.visibility.motionPaused = index.isMultiple(of: 2)
        })
    }

    @Test func typingWhileAReplyStreams() async throws {
        let label = "composer (40 turns, streaming)"
        let thread = ComposerThread(messages: 80, focused: true, animated: false, running: true)
        defer { thread.close() }
        try await thread.waitUntilReady()
        try await thread.settle()
        add(label, "keystroke", try await measure(thread.window, 20) { _ in thread.type("x") })
    }

    /// A Project's conversation on its coordinator's thread: 120 turns, 40 tasks, a typed task receipt in every third reply.
    @Test func aProjectConversation() async throws {
        let label = "project conversation (120 turns, 40 tasks)"
        let fixture = try await ProjectConversationFixture()
        defer { fixture.close() }
        try await Task.sleep(for: RenderCostReport.atRest)
        ListPerf.settle(fixture.window)
        add(label, "streamed chunk", try await measure(fixture.window, 20) { await fixture.stream($0) })
    }

    @Test func findInALongThread() async throws {
        let label = "find (300 turns)"
        let thread = FakeThread(ThreadFixture.snapshot(ThreadFixture.history(600)), focused: true, deckHosting: true)
        defer { thread.close() }
        try await thread.waitUntilReady()
        try await Task.sleep(for: RenderCostReport.atRest)
        add(label, "open ⌘F", try await measure(thread.window, 1) { _ in thread.commands.send(.find, to: "fake") })
        try await eventuallyOnMain("the find field to take the keyboard") {
            ListPerf.settle(thread.window)
            return ThreadFindTests.focusedField(in: thread.window) == "Find in thread"
        }
        let editor = try #require(thread.window.window.firstResponder as? NSTextView)
        add(label, "keystroke", try await measure(thread.window, 6) { index in
            editor.insertText(String("Answer"[String.Index(utf16Offset: index, in: "Answer")]),
                              replacementRange: NSRange(location: (editor.string as NSString).length, length: 0))
        })
    }
}
