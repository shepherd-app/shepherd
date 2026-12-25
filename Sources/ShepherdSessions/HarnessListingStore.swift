import Foundation
import ShepherdCore
import ShepherdProtocol

/// The models each harness on this Mac last listed, kept so a picker has them the moment the host starts, while the harness is
/// asked again (`HarnessOffer`). A cache, never a source: a file that can't be read is nothing, and the next answer replaces it.
struct HarnessListingStore: Sendable {
    /// Where the files go; nil keeps nothing.
    let directory: URL?
    private static let writes = DispatchQueue(label: "shepherd.harness-listings", qos: .utility)

    private func file(_ engine: AgentEngine) -> URL? {
        guard let directory, !engine.rawValue.isEmpty,
              engine.rawValue.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { return nil }
        return directory.appendingPathComponent(engine.rawValue + ".json")
    }

    func load(_ engine: AgentEngine) -> ModelListing? {
        guard let file = file(engine), let data = try? Data(contentsOf: file),
              let listing = try? JSONDecoder().decode(ModelListing.self, from: data), !listing.models.isEmpty else { return nil }
        return listing
    }

    /// Off the caller's thread, in the order asked. An empty list (signed out) keeps none.
    func save(_ listing: ModelListing, of engine: AgentEngine) {
        guard let directory, let file = file(engine) else { return }
        Self.writes.async {
            guard !listing.models.isEmpty else {
                try? FileManager.default.removeItem(at: file)
                return
            }
            guard let data = try? JSONEncoder().encode(listing) else { return }
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try? data.write(to: file, options: .atomic)
        }
    }

    /// Waits for the writes asked for so far.
    func flush() { Self.writes.sync {} }
}
