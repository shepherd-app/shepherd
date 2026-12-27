import AppKit
import Foundation
import Network
import ShepherdCore

/// Server queue only. The file is a sibling of (never inside) the synced Fleet store.
struct FleetAvailability {
    private struct Snapshot: Codable {
        var history: FleetReliability.History
        var through: Date
    }

    private let file: URL
    private(set) var history = FleetReliability.History()
    private var lastWrite: Date?
    private var dirty = false
    // An interface alone doesn't establish that the sender can reach its fleet. Require
    // another successful link within three existing keep-alive intervals; never dial to measure.
    private static let freshness: TimeInterval = 90
    private var live: [UUID: Date] = [:]
    private var online = false
    private var awake = true

    init(directory: URL, paired: Set<UUID>, now: Date) {
        file = directory.appendingPathComponent("availability.json")
        guard let stream = try? FileHandle(forReadingFrom: file) else { return }
        defer { try? stream.close() }
        guard let data = try? stream.read(upToCount: 256 * 1024), data.count < 256 * 1024,
              let saved = try? JSONDecoder().decode(Snapshot.self, from: data),
              saved.through <= now else { return }
        history = saved.history
        for id in Set(history.observations.map(\.hostID)).subtracting(paired) { history.forget(id) }
        history.stopWatching(at: saved.through)
        history.prune(now: now)
        dirty = history != saved.history
    }

    mutating func path(_ satisfied: Bool, at now: Date) {
        online = satisfied
        if !online { stopWatching(at: now) }
    }

    mutating func sleep(_ sleeping: Bool, at now: Date) {
        // Fence on wake too, even if the host was suspended before handling sleep.
        awake = !sleeping
        stopWatching(at: now)
    }

    mutating func expire(at now: Date) {
        guard let last = live.values.max() else { return }
        // One answering Mac can witness a failed dial, not another Mac's continued health.
        for (id, seen) in live where now.timeIntervalSince(seen) > Self.freshness {
            live[id] = nil
            record(.unobserved, id, seen)
        }
        // No witness left: close any ongoing failures at the last confirmed contact.
        if live.isEmpty { history.stopWatching(at: last) }
    }

    mutating func link(_ id: UUID, up: Bool, at now: Date) {
        guard awake && online else { return }
        expire(at: now)
        if up {
            live[id] = now
            record(.reachable, id, now)
        } else if live.keys.contains(where: { $0 != id }) {
            live[id] = nil
            record(.unreachable, id, now)
        } else {
            // In a two-Mac fleet there is no independent witness: no outage penalty.
            stopWatching(at: now)
        }
        save(at: now)
    }

    private mutating func record(_ kind: FleetReliability.Kind, _ id: UUID, _ now: Date) {
        guard history.observations.last(where: { $0.hostID == id })?.kind != kind else { return }
        history.record(kind, of: id, at: now)
        dirty = true
    }

    mutating func stopWatching(at now: Date) {
        expire(at: now)
        if !live.isEmpty {
            history.stopWatching(at: now)
            dirty = true
        }
        live.removeAll()
    }

    mutating func forget(_ id: UUID, at now: Date) {
        expire(at: now)
        live[id] = nil
        history.forget(id)
        if live.isEmpty { history.stopWatching(at: now) }
        dirty = true
        save(at: now, force: true)
    }

    /// Coalesce flapping and dial retries. Existing keep-alives checkpoint steady
    /// observations every five minutes. Losing the tail in a crash only loses evidence.
    mutating func save(at now: Date, force: Bool = false) {
        guard dirty || !live.isEmpty else { return }
        if !force, let lastWrite, now.timeIntervalSince(lastWrite) < (dirty ? 60 : 300) { return }
        lastWrite = now
        // Even uninterrupted links age earlier outages out of the window.
        history.prune(now: now)
        do {
            let data = try JSONEncoder().encode(Snapshot(history: history, through: now))
            try data.write(to: file, options: .atomic)
            dirty = false
        } catch {
            // Optional local evidence must never block Fleet.
        }
    }
}

/// No path details leave the callback. Power and path events join the same queue as the links.
final class FleetSenderWatch {
    private let monitor = NWPathMonitor()
    private let center = NSWorkspace.shared.notificationCenter
    private var tokens: [NSObjectProtocol] = []

    init(queue: DispatchQueue, path: @escaping @Sendable (Bool) -> Void, sleep: @escaping @Sendable (Bool) -> Void) {
        monitor.pathUpdateHandler = { path($0.status == .satisfied) }
        monitor.start(queue: queue)
        for (name, sleeping) in [(NSWorkspace.willSleepNotification, true), (NSWorkspace.didWakeNotification, false)] {
            tokens.append(center.addObserver(forName: name, object: nil, queue: nil) { _ in
                queue.async { sleep(sleeping) }
            })
        }
    }

    deinit {
        monitor.cancel()
        for token in tokens { center.removeObserver(token) }
    }
}
