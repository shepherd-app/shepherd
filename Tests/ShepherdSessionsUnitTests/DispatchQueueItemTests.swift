import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions

/// A prompt handed to pi goes back to the queue, and into the recovery checkpoint, as the message it was.
@Suite("Dispatch as a queued message")
struct DispatchQueueItemTests {
    typealias Item = RPCThreadState.QueueItem

    private static func item(_ text: String) -> Item {
        Item(entry: NativeQueuedMessage(id: UUID(), text: text, sentAt: 1), images: [])
    }

    private static func dispatch(id: UUID = UUID(), text: String, items: [Item]) -> RPCThreadState.Dispatch {
        RPCThreadState.Dispatch(id: id, text: text, parts: nil, items: items, expectsMessage: true)
    }

    @Test func aDirectSendKeepsItsWordsElementsContextAndPayloads() {
        let element = BrowserElement(page: "http://localhost:5173", selector: "button.pay", label: "Pay", width: 100, height: 40)
        let image = NativeImage(mimeType: "image/png", data: Data([0x89, 0x50]), name: "screen.png")
        let payload = UUID(), result = UUID()
        var sent = Self.dispatch(text: "<record>\n\nTighten this", items: [])
        sent.context = "<record>\n\n"
        sent.elements = [element]
        sent.images = [image]
        sent.sentAt = 42
        sent.designPayloads = [payload]
        sent.fleetResultID = result
        let item = sent.queueItem
        #expect(item.entry == NativeQueuedMessage(id: sent.id, text: "Tighten this", images: [NativeQueuedImage(mimeType: "image/png", name: "screen.png")],
                                                  sentAt: 42, elements: [element]))
        #expect(item.images == [image] && item.context == sent.context && item.designPayloads == [payload] && item.fleetResultID == result)
        #expect(item.goesAlone)
        #expect(item.promptText == sent.text)
    }

    @Test func aSingleQueuedMessageGoesBackUnchanged() {
        let queued = Self.item("then the docs")
        #expect(Self.dispatch(id: queued.entry.id, text: "then the docs", items: [queued]).queueItem == queued)
    }

    /// pi's history names only the dispatch, so a batch is never split: it could resend what pi already read.
    @Test func aBatchGoesBackAsOneMessageUnderTheDispatchsID() {
        let batch = [Self.item("first"), Self.item("second")]
        let sent = Self.dispatch(id: batch[0].entry.id, text: "first\n\nsecond", items: batch)
        let item = sent.queueItem
        #expect(item.entry.id == sent.id && item.entry.text == "first\n\nsecond" && item.goesAlone)
    }

    @Test func authorizationIDsSurviveQueueCheckpointEncoding() throws {
        let authorization = UUID()
        let item = Item(entry: NativeQueuedMessage(id: UUID(), text: "private continuation", sentAt: 1),
                        images: [], authorizationIDs: [authorization])
        let encoded = try JSONEncoder().encode(item)
        let restored = try JSONDecoder().decode(Item.self, from: encoded)
        #expect(restored == item)
        #expect(restored.authorizationIDs == [authorization])

        var legacyObject = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacyObject.removeValue(forKey: "authorizationIDs")
        let legacy = try JSONDecoder().decode(Item.self, from: JSONSerialization.data(withJSONObject: legacyObject))
        #expect(legacy.authorizationIDs == nil, "older recovery checkpoints have no runtime authority token")
    }

    @Test func reviewDispatchSurvivesQueueCheckpointEncoding() throws {
        let review = ReviewDispatch(thread: AgentID(), token: UUID())
        let item = Item(entry: NativeQueuedMessage(id: UUID(), text: "review findings", sentAt: 1), images: [], review: review)
        let restored = try JSONDecoder().decode(Item.self, from: JSONEncoder().encode(item))
        #expect(restored.review == review)
    }
}
