import Foundation
import ShepherdCore

/// What each Mac last said it holds (`ShepherdState`), kept on this device so a launch draws its threads from the first frame, as a
/// dropped connection does: the sidebar's rows, a restored thread's title and composer are the last known ones, dimmed until the Mac
/// answers, instead of absent until it does (the first frames drew one layout and the answer drew another).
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
    }

    private static let version = 1

    private func file(_ host: UUID) -> URL? {
        directory?.appending(path: host.uuidString + ".json", directoryHint: .notDirectory)
    }

    /// The state last kept for `host`, if any and readable.
    public func load(_ host: UUID) -> ShepherdState? {
        guard let file = file(host), let data = try? Data(contentsOf: file),
              let entry = try? JSONDecoder().decode(Entry.self, from: data), entry.version == Self.version else { return nil }
        return entry.state
    }

    /// Keeps `state` as `host`'s last known; false when it was not kept.
    @discardableResult
    public func save(_ state: ShepherdState, for host: UUID) -> Bool {
        guard let directory, let file = file(host),
              let data = try? JSONEncoder().encode(Entry(version: Self.version, state: state)), data.count <= limit else { return false }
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
