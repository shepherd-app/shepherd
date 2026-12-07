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

/// What the thread and the workspace cost the main thread for the changes they take most often
/// (a streamed chunk, a poll, a switch, a status report), printed as `PERF | … | … | …`.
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

    /// Main-thread milliseconds for `change` and the update, layout, and display it causes.
    private func cost(_ window: OffscreenWindow, _ change: () async -> Void) async -> Double {
        await MainThreadCPU.milliseconds {
            await change()
            ListPerf.settle(window)
        }
    }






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

/// A long fence and what the process holds.
enum FenceStream {
    /// `lines` lines of Python: functions with docstrings, comments, strings and numbers.
    static func python(lines: Int) -> String {
        var out: [String] = []
        var index = 0
        while out.count < lines {
            out += [
                "",
                "def handler_\(index)(request, limit=\(index % 97)):",
                "    \"\"\"Handle request \(index) and return the sheep that fit.\"\"\"",
                "    # count the flock before anything else",
                "    flock = [name for name in request.names if len(name) > \(index % 7)]",
                "    if not flock:",
                "        return {\"status\": \"empty\", \"id\": \(index)}",
                "    return {\"status\": \"ok\", \"count\": len(flock), \"limit\": limit}",
            ]
            index += 1
        }
        return out.prefix(lines).joined(separator: "\n")
    }

    struct Memory {
        var heap: Int
        var footprint: UInt64
        var peakFootprint: UInt64

        var heapMB: Double { Double(heap) / 1_048_576 }
        var footprintMB: Double { Double(footprint) / 1_048_576 }
        var peakFootprintMB: Double { Double(peakFootprint) / 1_048_576 }

        /// The malloc heap in use, and the footprint the kernel charges the process.
        static func now() -> Memory {
            var stats = malloc_statistics_t()
            malloc_zone_statistics(nil, &stats)
            var info = rusage_info_v4()
            _ = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
            }
            return Memory(heap: Int(stats.size_in_use), footprint: info.ri_phys_footprint, peakFootprint: info.ri_lifetime_max_phys_footprint)
        }
    }
}
