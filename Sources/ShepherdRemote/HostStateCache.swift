import Foundation
import ShepherdCore

/// What else a launch needs to know about a Mac to draw its first frame as its last one, kept beside its state.
public struct HostFacts: Codable, Equatable, Sendable {
    /// Why the Mac could not be reached the last time this device tried; nil when it answered. Home draws its notice from the first
    /// frame, instead of pushing the list down when the connection fails a moment later.
    public var unreachable: RemoteHostFailure?
    /// Whether its agents took images the last time a thread said what its agent offers (`ComposerAttachPlan`); nil when none has.
    /// The composer's + is there, or not, from the first frame.
    public var takesImages: Bool?

    public init(unreachable: RemoteHostFailure? = nil, takesImages: Bool? = nil) {
        self.unreachable = unreachable
        self.takesImages = takesImages
    }
}

/// What each Mac last said it holds (`ShepherdState`), kept on this device so a launch draws its threads from the first frame, as a
/// dropped connection does: the sidebar's rows, a restored thread's title and composer are the last known ones, dimmed until the Mac
/// answers, instead of absent until it does (the first frames drew one layout and the answer drew another). With it, what the first
/// frame needs of the Mac besides its threads (`HostFacts`).
///
/// One file per Mac, `<directory>/<host id>.json`, written whole and atomically. It is a cache, never a source: anything unreadable,
/// too large or from a later format is nothing, and the live state replaces it. Thread-safe.
public struct HostStateCache: Sendable {
    /// Where the files go; nil keeps nothing (tests, and the fixture checks that must not write).
    public let directory: URL?
    /// A state past this many bytes is not kept: it would cost the launch more than the first frame is worth.
    public let limit: Int

    public init(directory: URL?, limit: Int = 4_000_000) {
        self.directory = directory
        self.limit = limit
    }

    public static let none = HostStateCache(directory: nil)

    /// The shipped app's: the system's caches folder, which it may empty when space is short.
    public static var standard: HostStateCache {
        HostStateCache(directory: URL.cachesDirectory.appending(path: "host-state", directoryHint: .isDirectory))
    }

    private struct Entry: Codable {
        var version: Int
        var state: ShepherdState
        /// Absent from a file written before facts were kept.
        var facts: HostFacts?
    }

    private static let version = 1

    private func file(_ host: UUID) -> URL? {
        directory?.appending(path: host.uuidString + ".json", directoryHint: .notDirectory)
    }

    private func entry(_ host: UUID) -> Entry? {
        guard let file = file(host), let data = try? Data(contentsOf: file),
              let entry = try? JSONDecoder().decode(Entry.self, from: data), entry.version == Self.version else { return nil }
        return entry
    }

    /// The state last kept for `host`, if any and readable.
    public func load(_ host: UUID) -> ShepherdState? { entry(host)?.state }

    /// The facts last kept for `host`; none known when nothing is kept or the file is from before facts were.
    public func facts(_ host: UUID) -> HostFacts { entry(host)?.facts ?? HostFacts() }

    /// Keeps `state` and `facts` as `host`'s last known; false when they were not kept.
    @discardableResult
    public func save(_ state: ShepherdState, for host: UUID, facts: HostFacts = HostFacts()) -> Bool {
        guard let directory, let file = file(host),
              let data = try? JSONEncoder().encode(Entry(version: Self.version, state: state, facts: facts)), data.count <= limit else { return false }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// Drops what was kept for `host` (it was forgotten).
    public func forget(_ host: UUID) {
        if let file = file(host) { try? FileManager.default.removeItem(at: file) }
    }
}
