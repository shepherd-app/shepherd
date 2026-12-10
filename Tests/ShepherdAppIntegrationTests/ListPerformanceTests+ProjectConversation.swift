import Testing
@testable import ShepherdApp

extension ListPerformanceTests {
    /// A streamed chunk in a Project's conversation redraws its streaming reply alone, as in any thread: never the thread, the
    /// composer or the turns above it. The conversation used to rebuild the whole thread for every chunk (thread.view 5,
    /// thread.agentTurn 80 and thread.rowBuilder 165 for these five).
    @Test func aStreamedChunkInAProjectConversationRedrawsOnlyItsReply() async throws {
        let fixture = try await ProjectConversationFixture()
        defer { fixture.close() }
        try await atRest(fixture.window)
        await fixture.stream(0)
        ListPerf.settle(fixture.window)

        let rows = try await counting(fixture.window) {
            for index in 1...5 {
                await fixture.stream(index)
                ListPerf.settle(fixture.window)
            }
        }

        #expect(rows["thread.liveRow", default: 0] >= 5, "the reply streamed: \(rows)")
        #expect(rows["thread.view", default: 0] == 0, "\(rows)")
        #expect(rows["composer.body", default: 0] == 0, "\(rows)")
        #expect(rows["thread.agentTurn", default: 0] <= 5 * 2, "only the streaming turn redraws: \(rows)")
    }
}
