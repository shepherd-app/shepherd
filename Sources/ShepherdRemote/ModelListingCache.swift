import Foundation
import ShepherdProtocol

/// The models each Mac last listed, kept on this device so a picker opens on them at once, after a relaunch too, while the Mac is
/// asked again. One file per Mac, `<directory>/<host id>.json`. A cache, never a source: anything unreadable or from a later format
/// is nothing, and the next answer replaces it.
public struct ModelListingCache: Sendable {
    /// Where the files go; nil keeps nothing (tests and fixtures).
    public let directory: URL?

    public init(directory: URL?) { self.directory = directory }

    public static let none = ModelListingCache(directory: nil)

    /// The phone and tablet app's: the system's caches folder, which it may empty when space is short.
    public static var standard: ModelListingCache {
        ModelListingCache(directory: URL.cachesDirectory.appending(path: "model-listings", directoryHint: .isDirectory))
    }

    private struct Entry: Codable {
        var version: Int
        var listing: ModelListing
    }

    private static let version = 1
    /// Writes happen in the order they were asked for, off the caller's thread.
    private static let writes = DispatchQueue(label: "shepherd.model-listings", qos: .utility)

    private func file(_ host: UUID) -> URL? {
        directory?.appending(path: host.uuidString + ".json", directoryHint: .notDirectory)
    }

    public func load(_ host: UUID) -> ModelListing? {
        guard let file = file(host), let data = try? Data(contentsOf: file),
              let entry = try? JSONDecoder().decode(Entry.self, from: data), entry.version == Self.version else { return nil }
        return entry.listing
    }

    public func save(_ listing: ModelListing, for host: UUID) {
        guard let directory, let file = file(host) else { return }
        Self.writes.async {
            guard let data = try? JSONEncoder().encode(Entry(version: Self.version, listing: listing)) else { return }
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? data.write(to: file, options: .atomic)
        }
    }

    public func forget(_ host: UUID) {
        guard let file = file(host) else { return }
        Self.writes.async { try? FileManager.default.removeItem(at: file) }
    }

    /// Waits for the writes asked for so far.
    public func flush() { Self.writes.sync {} }
}

/// Each Mac's models as this device last heard them, from memory or `ModelListingCache`.
@MainActor @Observable
public final class KnownModels {
    private var listings: [UUID: ModelListing] = [:]
    /// What the files held, apart from `listings` so a view that reads one isn't told it changed.
    @ObservationIgnored private var kept: [UUID: ModelListing] = [:]
    @ObservationIgnored private var read: Set<UUID> = []
    @ObservationIgnored private let cache: ModelListingCache

    public init(cache: ModelListingCache = .none) { self.cache = cache }

    /// Reads the file the first time a Mac is asked about (`recall`), so nothing waits on it at launch.
    public subscript(host: UUID) -> ModelListing? {
        if !read.contains(host) { recall(host) }
        return listings[host] ?? kept[host]
    }

    public func learn(_ listing: ModelListing, of host: UUID) {
        let last = self[host]
        guard last != listing else { return }
        // A harness that couldn't be read just now doesn't cost the models it listed before.
        if let last, listing.failedEngines.contains(where: { !last.models(of: $0).models.isEmpty }) { return }
        listings[host] = listing
        cache.save(listing, for: host)
    }

    public func forget(_ host: UUID) {
        read.insert(host)
        kept[host] = nil
        if listings[host] != nil { listings[host] = nil }
        cache.forget(host)
    }

    private func recall(_ host: UUID) {
        read.insert(host)
        kept[host] = cache.load(host)
    }
}
