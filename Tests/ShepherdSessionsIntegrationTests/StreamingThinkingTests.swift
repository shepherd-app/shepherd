import Foundation
import Testing
import ShepherdProtocol
@testable import ShepherdSessions

@Suite("Streaming thinking")
struct StreamingThinkingTests {
    /// The text a turn streams chunk by chunk normalizes to what normalizing it whole gives, however many chunks it came in.
    @Test(arguments: [1, 1_000])
    func chunksNormalizeLikeTheWholeText(chunks: Int) {
        let chunk = String(repeating: "word ", count: 15) + "\n\n"
        var thinking = StreamingThinking()
        for _ in 0..<chunks { thinking.append(chunk) }
        #expect(thinking.normalized == RPCContentBlock.normalizedThinking(String(repeating: chunk, count: chunks)))
    }
}
