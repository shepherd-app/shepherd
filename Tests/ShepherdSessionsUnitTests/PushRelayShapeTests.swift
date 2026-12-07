import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdTestKit

/// One event goes to the relay in each shape it may take, newest first, and the same shape is never sent twice.
@Suite("Push relay shapes")
struct PushRelayShapeTests {
    /// 74e8c9927: each shape was encoded by a fresh `JSONEncoder`, whose key order can differ between two encodes of the same
    /// value, so an event with no detail went out as its detail shape and again, byte-different but the same, as its rich
    /// shape: a relay that refused the first was asked the same thing twice. Two encodes can match by luck, so many
    /// events are sent, each through a new host (its relay starts at the newest shape).
    @Test func anEventWithoutDetailIsNeverSentTwiceInTheSameShape() throws {
        let dir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        for trial in 0..<200 {
            let queue = DispatchQueue(label: "push.shapes")
            let pushes = PushNotifications(file: dir.appendingPathComponent("push-\(trial).json"), queue: queue)
            let sent = Locked<[[String: AnyHashable]]>([])
            try queue.sync {
                try pushes.register(RemotePushRegistration(id: UUID().uuidString, sendToken: String(repeating: "a", count: 64)))
                pushes.transport = { request, finished in
                    let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: AnyHashable]) ?? [:]
                    sent.withValue { $0.append(body) }
                    // A relay that predates the stack fields refuses them.
                    finished(body["group"] == nil ? 202 : 400)
                    return {}
                }
                pushes.send(agentID: AgentID(), kind: .done, title: "Investigate the ledger", preview: "Done.", subtitle: "Turn finished")
            }
            // Each refusal's fallback is posted from the queue; a third shape would be posted by the second hop.
            queue.sync {}
            queue.sync {}
            let bodies = sent.current
            let once = bodies.count == 2 && Set(bodies).count == 2
            #expect(once, "trial \(trial): the rich shape, then the legacy one, each once: \(bodies.map { $0.keys.sorted() })")
            if !once { return }
        }
    }
}
