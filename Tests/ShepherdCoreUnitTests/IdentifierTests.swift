import Foundation
import Testing
import ShepherdCore

@Suite("Typed identifiers")
struct IdentifierTests {
    @Test func generatedIDsAreUniqueLowercaseUUIDs() throws {
        let a = AgentID(), b = AgentID()
        #expect(a != b)
        #expect(a.rawValue == a.rawValue.lowercased())
        #expect(UUID(uuidString: a.rawValue) != nil)
    }

    @Test func encodesAsABareJSONString() throws {
        let id = SpaceID(rawValue: "space-1")
        #expect(String(decoding: try JSONEncoder().encode(id), as: UTF8.self) == #""space-1""#)
        #expect(try Fixture.decode(SpaceID.self, #""space-1""#) == id)
    }

}
