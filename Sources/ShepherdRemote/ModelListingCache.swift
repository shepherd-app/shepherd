import Foundation
import ShepherdCore
import ShepherdProtocol

/// What each Mac last answered, kept on this device so a page opens on it at once, after a relaunch too, while the Mac is asked
/// again. One file per Mac, `<directory>/<host id>.json`. A cache, never a source: anything unreadable or from a later format
/// is nothing, and the next answer replaces it.
public struct HostListingCache<Listing: Codable & Sendable>: Sendable {
    /// Where the files go; nil keeps nothing (tests and fixtures).
    public let directory: URL?

    public init(directory: URL?) { self.directory = directory }

    public static var none: Self { Self(directory: nil) }

    private struct Entry: Codable {
        var version: Int
        var listing: Listing
    }

    /// 2: a list from before could hold only the models built into Claude Code.
    private static var version: Int { 2 }

    private func file(_ host: UUID) -> URL? {
        directory?.appending(path: host.uuidString + ".json", directoryHint: .notDirectory)
    }

    public func load(_ host: UUID) -> Listing? {
        guard let file = file(host), let data = try? Data(contentsOf: file),
              let entry = try? JSONDecoder().decode(Entry.self, from: data), entry.version == Self.version else { return nil }
        return entry.listing
    }

    public func save(_ listing: Listing, for host: UUID) {
        guard let directory, let file = file(host) else { return }
        listingWrites.async {
            guard let data = try? JSONEncoder().encode(Entry(version: Self.version, listing: listing)) else { return }
            // Account rows can name the person: readable by this user alone.
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try? data.write(to: file, options: .atomic)
        }
    }

    public func forget(_ host: UUID) {
        guard let file = file(host) else { return }
        listingWrites.async { try? FileManager.default.removeItem(at: file) }
    }

    /// Waits for the writes asked for so far.
    public func flush() { listingWrites.sync {} }
}

/// Writes happen in the order they were asked for, off the caller's thread.
private let listingWrites = DispatchQueue(label: "shepherd.host-listings", qos: .utility)

/// The models each Mac last listed.
public typealias ModelListingCache = HostListingCache<ModelListing>
/// The accounts each Mac last listed, by `ClientHostConfig.Page`.
public typealias AccountListingCache = HostListingCache<[String: [HostProviderStatus]]>

extension HostListingCache {
    /// The phone and tablet app's: the system's caches folder, which it may empty when space is short.
    fileprivate static func caches(_ name: String) -> Self {
        Self(directory: URL.cachesDirectory.appending(path: name, directoryHint: .isDirectory))
    }
}

extension ModelListingCache {
    public static var standard: Self { caches("model-listings") }
}

extension AccountListingCache {
    public static var standard: Self { caches("account-listings") }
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
        // Opening on a previous catalog must not repeat an old logout or rejection.
        var cached = listings[host] ?? kept[host]
        cached?.museEmptyReason = nil
        return cached
    }

    /// Keeps what the Mac answered and returns it, with the models a harness that couldn't be read listed before
    /// (`ModelListing.keeping`): what to show in its place.
    @discardableResult
    public func learn(_ answer: ModelListing, of host: UUID) -> ModelListing {
        let last = self[host]
        let listing = last.map(answer.keeping) ?? answer
        guard (listings[host] ?? kept[host]) != listing else { return listing }
        listings[host] = listing
        cache.save(listing, for: host)
        return listing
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

extension ModelListing {
    /// This answer with the models `last` listed for each harness that couldn't be read just now: a failed read doesn't cost
    /// what was known. The failure stays said. A harness that answered with none is signed out, and keeps none.
    func keeping(_ last: ModelListing) -> ModelListing {
        var listing = self
        for engine in failedEngines where enabledHarnesses?.contains(engine.rawValue) != false {
            func isOfEngine(_ id: String) -> Bool { AgentEngine.parse(id).engine == engine }
            let kept: [String]
            if engine == .pi {
                kept = last.models
                guard !kept.isEmpty else { continue }
                listing.models = kept
                if let offered = listing.newThreadModels { listing.newThreadModels = kept + offered.filter { !isOfEngine($0) } }
            } else {
                kept = (last.newThreadModels ?? []).filter(isOfEngine)
                guard !kept.isEmpty else { continue }
                listing.newThreadModels = (listing.newThreadModels ?? listing.models).filter { !isOfEngine($0) } + kept
            }
            func merged<Value>(_ mine: [String: Value]?, _ theirs: [String: Value]?) -> [String: Value]? {
                var result = mine ?? [:]
                for id in kept { result[id] = theirs?[id] }
                return mine == nil && result.isEmpty ? nil : result
            }
            func merged(_ mine: [String]?, _ theirs: [String]?) -> [String]? {
                guard mine != nil || theirs != nil else { return nil }
                return (mine ?? []).filter { !kept.contains($0) } + (theirs ?? []).filter(kept.contains)
            }
            listing.thinkingLevels = merged(listing.thinkingLevels, last.thinkingLevels)
            listing.serviceTiers = merged(listing.serviceTiers, last.serviceTiers)
            listing.contexts = merged(listing.contexts, last.contexts)
            listing.names = merged(listing.names, last.names)
            listing.withoutThinking = merged(listing.withoutThinking, last.withoutThinking)
            listing.withoutImages = merged(listing.withoutImages, last.withoutImages)
            if let usual = last.defaultModel, kept.contains(usual), engine == .pi || listing.defaultModel == nil {
                listing.defaultModel = usual
            }
        }
        return listing
    }
}
