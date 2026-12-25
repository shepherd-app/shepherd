import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdTestKit
import ShepherdTestSupport
import Testing
@testable import ShepherdSessions

@Suite("The harness lists a host keeps")
struct HarnessListingStoreTests {
    private let scratch = ScratchDirectories()

    @Test func aListOutlivesTheHostUntilTheHarnessIsSignedOut() throws {
        let directory = try scratch.make().appendingPathComponent("harness-models")
        let store = HarnessListingStore(directory: directory)
        let listing = ModelListing(models: ["acme/large"], defaultModel: "acme/large", names: ["acme/large": "Large"])
        #expect(store.load(.codex) == nil)
        store.save(listing, of: .codex)
        store.flush()
        #expect(HarnessListingStore(directory: directory).load(.codex) == listing)
        #expect(store.load(.muse) == nil)

        try Data("not a list".utf8).write(to: directory.appendingPathComponent("muse.json"))
        #expect(store.load(.muse) == nil)

        store.save(ModelListing(models: [], defaultModel: nil), of: .codex)
        store.flush()
        #expect(store.load(.codex) == nil)
    }
}
