import Foundation
import ShepherdProtocol
import ShepherdRemote

/// The account's quota windows, as `agy usage --json` last answered them: no conversation is started and no model called.
/// Kept in Shepherd's Antigravity folder until the account may have changed.
final class AntigravityUsage: @unchecked Sendable {
    struct Snapshot: Codable, Equatable {
        var observedAt: Double
        var windows: [HostUsageWindow]
    }

    private let home: URL
    private let timeout: TimeInterval
    private let lock = NSLock()
    /// Raised by `clear`, so an answer asked for before it isn't kept.
    private var generation = 0
    private var askedAt: Double?
    private var asking = false
    private var reportedFailure = false

    init(home: URL, timeout: TimeInterval = 20) {
        self.home = home
        self.timeout = timeout
    }

    private var file: URL { home.appendingPathComponent("subscription-usage.json") }

    private func saved() -> Snapshot? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(Snapshot.self, from: data)
    }

    /// The last answer's windows that haven't reset since; nil when there are none.
    func known(now: Double = Date().timeIntervalSince1970) -> Snapshot? {
        guard var snapshot = lock.withLock({ saved() }) else { return nil }
        snapshot.windows.removeAll { $0.resetsAt.map { $0 <= now } ?? false }
        return snapshot.windows.isEmpty ? nil : snapshot
    }

    func clear() {
        lock.withLock {
            generation += 1
            askedAt = nil
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// Asks agy again once the last ask is a minute old, and says whether the windows changed. A failure keeps the last
    /// answer. Blocking: never call it on main or the server queue.
    func refresh(binary: URL, environment: [String: String], now: Double = Date().timeIntervalSince1970) -> Bool {
        let started = lock.withLock { () -> Int? in
            let last = max(askedAt ?? 0, saved()?.observedAt ?? 0)
            guard !asking, now - last >= 60 || now < last else { return nil }
            asking = true
            askedAt = now
            return generation
        }
        guard let started else { return false }
        try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let result = try? BoundedCommand.run([binary.path, "usage", "--json"], directory: home, environment: environment,
                                             input: Data(), timeout: timeout, outputLimit: 1 << 20)
        let windows = result.flatMap { $0.status == 0 ? Self.windows(in: $0.output) : nil }
        return lock.withLock {
            asking = false
            guard generation == started else { return false }
            guard let windows else {
                if !reportedFailure { ShepherdLog.warning("Antigravity didn't report its limits") }
                reportedFailure = true
                return false
            }
            let changed = saved()?.windows ?? [] != windows
            if let data = try? JSONEncoder().encode(Snapshot(observedAt: now, windows: windows)) {
                try? PiHome.write(data, to: file, mode: 0o600)
            }
            return changed
        }
    }

    private struct Quota: Decodable {
        struct Group: Decodable {
            var name: String?
            var buckets: [Bucket]?
        }
        struct Bucket: Decodable {
            var name: String?
            var window: String?
            var disabled: Bool?
            var remaining_fraction: Double?
            var reset_time: String?
        }
        var groups: [Group]
    }

    /// The metered buckets of the answer's quota, which may sit at the top or one level in; nil when it holds none.
    /// A bucket agy gave no fraction for has nothing to draw.
    static func windows(in data: Data) -> [HostUsageWindow]? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let inside = [object, object["quota"] as? [String: Any]].compactMap { $0 }
            + object.keys.sorted().compactMap { object[$0] as? [String: Any] }
        guard let found = inside.first(where: { $0["groups"] is [Any] }),
              let json = try? JSONSerialization.data(withJSONObject: found),
              let quota = try? JSONDecoder().decode(Quota.self, from: json) else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        func label(_ text: String?) -> String? {
            let text = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return text.isEmpty ? nil : String(text.prefix(60))
        }
        var windows: [HostUsageWindow] = []
        for group in quota.groups {
            var metered: [(span: String, bucket: String?, used: Double, reset: Double?)] = []
            for bucket in group.buckets ?? [] {
                guard bucket.disabled != true, let remaining = bucket.remaining_fraction, (0...1).contains(remaining) else { continue }
                // The spans other harnesses report read the same here.
                let span = switch bucket.window?.lowercased() {
                case "5h": "5-hour"
                case "weekly": "Week"
                default: label(bucket.name) ?? label(bucket.window)
                }
                guard let span else { continue }
                let reset = bucket.reset_time.flatMap { fractional.date(from: $0) ?? plain.date(from: $0) }
                metered.append((span, label(bucket.name), (1 - remaining) * 100, reset?.timeIntervalSince1970))
            }
            var taken: Set<String> = []
            for window in metered {
                var name = window.span
                // Two limits over one span are told apart by their own names, else by number.
                if metered.filter({ $0.span == window.span }).count > 1 {
                    name = "\(window.span) (\(window.bucket ?? "1"))"
                    var number = 1
                    while taken.contains(name) {
                        number += 1
                        name = "\(window.span) (\(window.bucket.map { $0 + " " } ?? "")\(number))"
                    }
                }
                taken.insert(name)
                if quota.groups.count > 1, let group = label(group.name) { name = group + " · " + name }
                windows.append(HostUsageWindow(name: name, usedPercent: window.used, resetsAt: window.reset))
            }
        }
        return Array(windows.prefix(12))
    }
}
