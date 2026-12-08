import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol

@Suite("Fleet designs wire")
struct FleetDesignsWireTests {
    @Test func everyRequestAndAnswerRoundTrips() throws {
        let design = RemoteDesignSamples.design
        let reference = try #require(DesignReference(designID: design, board: RemoteDesignSamples.board))
        let requests: [FleetDesignRequest] = [
            .list, .read(designID: design, path: nil), .read(designID: design, path: "A.dc.html"), .systems(designID: design),
            .system(namespace: "acme-web"), .pin(reference), .referenceCopy(reference),
            .referenceFile(copyID: UUID(), name: "A@2x.png", offset: 262_144), .referenceDone(copyID: UUID()),
        ]
        for request in requests {
            #expect(try JSONDecoder().decode(FleetDesignRequest.self, from: JSONEncoder().encode(request)) == request)
        }
        let results: [FleetDesignResult] = [
            .listing(designs: [Design(id: design, name: "Checkout funnel", createdAt: 1)], systems: []),
            .design(RemoteDesignSamples.snapshot),
            .board(DesignBoardSource(path: RemoteDesignSamples.board, source: "<x-dc></x-dc>", sha256: String(repeating: "a", count: 64), revision: 7)),
            .chunk(RemoteDesignChunk(sha256: String(repeating: "b", count: 64), offset: 0, total: 3, data: Data([1, 2, 3]))),
            .ok,
        ]
        for result in results {
            #expect(try JSONDecoder().decode(FleetDesignResult.self, from: JSONEncoder().encode(result)) == result)
        }
        let listing = FleetDesignsListing(designs: [FleetDesignSummary(id: design, name: "Checkout funnel", boardCount: 2, mac: "MacBook Pro", macID: UUID())],
                                          notes: ["Mac mini isn't connected now, so its designs aren't listed."])
        #expect(try JSONDecoder().decode(FleetDesignsListing.self, from: JSONEncoder().encode(listing)) == listing)
    }

    /// A grant saved before copies came from other Macs is this Mac's own.
    @Test func aSavedGrantDecodesAsThisMacsOwn() throws {
        let saved = #"{"designID":"design-1","board":"A.dc.html","revision":4,"grantedAt":1,"payload":"\#(UUID().uuidString)"}"#
        let grant = try JSONDecoder().decode(DesignGrant.self, from: Data(saved.utf8))
        #expect(grant.fleetHost == nil && grant.revision == 4)
        let mac = UUID()
        var copied = grant
        copied.fleetHost = mac
        #expect(try JSONDecoder().decode(DesignGrant.self, from: JSONEncoder().encode(copied)).fleetHost == mac)
    }

    /// A Mac lists the capability in its link's hello and offers it to members only, never to a device.
    @Test func membersOnly() {
        #expect(RemoteProtocol.fleetLinkClientCapabilities.contains(RemoteProtocol.fleetDesignsCapability))
        #expect(RemoteProtocol.fleetMemberCapabilities.contains(RemoteProtocol.fleetDesignsCapability))
        #expect(!FleetAccess.device.isOffered(RemoteProtocol.fleetDesignsCapability))
        #expect(RemoteProtocol.designCapabilities.contains(RemoteProtocol.designFleetReferencesCapability))
    }
}
