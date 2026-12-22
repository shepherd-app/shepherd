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

/// What scrolling and resizing rich threads cost the main thread, printed as `PERF | … | … | …`.
/// Timings depend on the machine, so this reports rather than asserts; the budgets that hold on
/// any machine are counts in `ListPerformanceTests` and `IdleCostTests`.
///
///     SHEPHERD_PERF_REPORT=1 swift test --filter RenderCostReport
@Suite("Render cost report", .mainActorExclusive,
       .enabled(if: ProcessInfo.processInfo.environment["SHEPHERD_PERF_REPORT"] != nil))
@MainActor
struct RenderCostReport {
    private let report = PerfReport()

    /// How long a thread just opened is left alone before measuring: what opening sets off
    /// (the composer reading the model catalog) lands first, instead of in the first change.
    static let atRest: Duration = .milliseconds(800)

    /// Real thread rows containing prose and code, rather than the short replies used by the
    /// mounted-workspace resize report. No input events are sent to the off-screen window.
    @Test(arguments: [12, 500])
    func scrollingAndResizingRichThreads(codeLines: Int) async throws {
        let label = "rich thread (60 turns, \(codeLines)-line code fences)"
        let reply = ThreadFixture.answer + "\n\n" + ListPerformanceTests.codeReply(codeLines)
        let key = try #require(nativeMarkdownBlocks(reply).compactMap { block -> CodeHighlightCache.Key? in
            guard case .code(let code, let language) = block else { return nil }
            return CodeHighlightCache.Key(fence: code, language: language)
        }.first)
        let messages = (0..<60).flatMap { index in
            [ThreadFixture.user("u\(index)", "Review implementation \(index)"), ThreadFixture.assistant("a\(index)", reply)]
        }
        let thread = FakeThread(ThreadFixture.snapshot(messages), header: true)
        defer { thread.close() }
        try await thread.waitUntilReady()
        try await eventuallyOnMain("syntax coloring to finish before measuring rich scrolling") {
            CodeHighlightCache.cached(key) != nil
        }
        #expect(CodeHighlightCache.cached(key)?.runs.contains { run in
            let color: Color? = run.foregroundColor
            return color != nil
        } == true,
                "the measured thread must contain syntax colors, not a plain-text fallback")
        try await Task.sleep(for: Self.atRest)
        let scroll = try #require(ListPerf.scrollView(in: thread.window))
        #expect(scroll.frame.height <= thread.window.host.bounds.height, "measure the thread, not a nested code scroller")
        let startOffset = scroll.contentView.bounds.origin.y
        let up = ListPerf.scroll(thread.window, scroll, step: -200, steps: 60) { thread.input.readerScrolled(upward: true) }
        let upOffset = scroll.contentView.bounds.origin.y
        #expect(upOffset < startOffset, "the reader must move toward older turns")
        let down = ListPerf.scroll(thread.window, scroll, step: 200, steps: 60) { thread.input.readerScrolled(upward: false) }
        #expect(scroll.contentView.bounds.origin.y > upOffset, "the reader must move back toward the tail")
        report.add("\(label) ↑", scroll: up)
        report.add("\(label) ↓", scroll: down)
        var costs: [Double] = []
        let counts = ListPerf.counting {
            for step in Array(0..<50) + Array((0..<50).reversed()) {
                let start = ListPerf.threadCPU()
                thread.window.window.setContentSize(CGSize(width: 900 - CGFloat(step) * 8, height: 600))
                ListPerf.settle(thread.window)
                costs.append(ListPerf.threadCPU() - start)
            }
        }
        report.add(label, "resize: main-thread CPU per 8 pt frame (median)", ms: MainThreadCPU.median(costs))
        report.add(label, "resize: work", counts: counts)
        #expect(thread.store.rows.count == messages.count)
    }
}
