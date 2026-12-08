import Foundation
import ShepherdCore
import ShepherdProtocol
import Testing

/// A thread started on another Mac with design pieces (`fleet.designs.v2`): the pieces ride the New thread request, the dispatch
/// and the record, decode as none from an older build, and are written only when there are some.
struct FleetDesignsWireTests {
    static let piece = "shepherd-design-ref://local/c3645b52-14d1-4ff9-ae5e-5e750d9848c2/A"
    static let mac = UUID(uuidString: "9b2f6c1e-4a7d-4e0b-8c3a-2d5f7a9b1c0e")!

    @Test func designPiecesRoundTripAndDecodeAsNoneFromAnOlderBuild() throws {
        let plain = FleetUserThread(spaceID: SpaceID(rawValue: "s"), task: "Build it")
        #expect(!String(decoding: try JSONEncoder().encode(plain), as: UTF8.self).contains("designReferences"))
        let thread = FleetUserThread(spaceID: SpaceID(rawValue: "s"), task: "Build it", designReferences: [Self.piece])
        #expect(try JSONDecoder().decode(FleetUserThread.self, from: JSONEncoder().encode(thread)) == thread)

        let sender = FleetDispatchSender(hostID: Self.mac, hostName: "MacBook Pro", agentID: nil, agentTitle: "", depth: nil)
        let create = FleetDispatchCreate(dispatchID: UUID(), kind: .userThread, task: "Build it", title: "Build it", repoKey: "k",
                                         from: sender, designReferences: [Self.piece])
        #expect(try JSONDecoder().decode(FleetDispatchCreate.self, from: JSONEncoder().encode(create)) == create)
        var older = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(create)) as? [String: Any])
        older["designReferences"] = nil
        #expect(try JSONDecoder().decode(FleetDispatchCreate.self, from: JSONSerialization.data(withJSONObject: older)).designReferences.isEmpty)

        let record = FleetDispatchRecord(kind: .userThread, parentHostID: Self.mac, parentHostName: "x", title: "t", task: "t", repoKey: "k",
                                         designReferences: [Self.piece], createdAt: 1)
        #expect(try JSONDecoder().decode(FleetDispatchRecord.self, from: JSONEncoder().encode(record)).designReferences == [Self.piece])
        var stored = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
        stored["designReferences"] = nil
        #expect(try JSONDecoder().decode(FleetDispatchRecord.self, from: JSONSerialization.data(withJSONObject: stored)).designReferences.isEmpty)
    }

    /// A Mac on an older Shepherd isn't chosen for a thread that starts with design pieces, and one named is refused with why.
    @Test func aMacThatDoesntShareDesignsIsntReadyForAThreadWithPieces() {
        let older = FleetPlacement.Mac(hostID: Self.mac, name: "Mac mini", isLocal: false, connected: true, hasRepo: true, lacks: [.sharedDesigns])
        #expect(older.problems(needsXcode: false) == ["a Shepherd that shares designs"])
    }
}
