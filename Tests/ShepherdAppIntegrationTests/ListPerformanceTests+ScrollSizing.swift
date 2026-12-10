import AppKit
import Testing
@testable import ShepherdApp

extension ListPerformanceTests {
    /// A streamed chunk asks the transcript's scroll view for its minimum height at most twice: the find bar and a move's card sit
    /// above the scroll view and the composer's room is a content margin, so no inset over the scroll view measures the eager tail
    /// again for the chunk. As insets (move card, find bar, composer padding) each asked once per layout pass it took part in:
    /// sixty minimum measures for these five chunks.
    @Test func aStreamedChunkAsksTheScrollViewForItsMinimumHeightAtMostTwice() async throws {
        let thread = FakeThread(ThreadFixture.snapshot(ThreadFixture.history(40), running: true), deckHosting: true)
        defer { thread.close() }
        try await thread.waitUntilReady()
        try await atRest(thread.window)
        func serve(_ lines: Int) async {
            var next = thread.snapshot
            next.revision += 1
            next.provisional = [ThreadFixture.streaming(Self.codeReply(lines))]
            await thread.serve(next)
            ListPerf.settle(thread.window)
        }
        await serve(4)
        try await atRest(thread.window)

        let rows = try await counting(thread.window) {
            for chunk in 1...5 { await serve(4 + chunk) }
        }

        #expect(rows["thread.liveRow", default: 0] >= 5, "the reply streamed: \(rows)")
        withKnownIssue("older SwiftUI measures the transcript for each inset over it", isIntermittent: true) {
            #expect(rows["layout.threadScrollMinimum", default: 0] <= 5 * 2, "\(rows)")
        } when: { ListPerf.olderLazyStacks }
    }
}
