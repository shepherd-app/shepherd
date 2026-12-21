import Foundation
import ShepherdProtocol

/// MSP usage/read and usage/changed are observations, never an entitlement or login probe.
/// Only persist the two counters, their resets and the time Muse observed them.
public struct MuseUsage: Codable, Sendable {
    struct Window: Codable, Sendable {
        let usedPercent: Int
        let resetsAtMs: Int64
        let windowDurationMins: Int?
    }
    let observedAtMs: Int64
    let window: Window
    let weekly: Window

    private static func file(_ home: URL) -> URL { home.appendingPathComponent("subscription-usage.json") }

    private static func read(_ home: URL) -> Self? {
        guard let data = try? Data(contentsOf: file(home)) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    static func record(_ params: [String: Any], home: URL) throws {
        let snapshot = try JSONDecoder().decode(Self.self, from: JSONSerialization.data(withJSONObject: params))
        guard snapshot.observedAtMs > 0, snapshot.window.usedPercent >= 0, snapshot.weekly.usedPercent >= 0,
              (snapshot.window.windowDurationMins ?? 0) > 0 else { return }
        // A slower thread can receive an older observation after a newer one has arrived.
        let lock = open(home.appendingPathComponent("usage.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { return }
        defer { close(lock) }
        guard flock(lock, LOCK_EX) == 0, (read(home)?.observedAtMs ?? 0) < snapshot.observedAtMs else { return }
        try PiHome.write(JSONEncoder().encode(snapshot), to: file(home), mode: 0o600)
    }

    public static func clear(home: URL) { try? FileManager.default.removeItem(at: file(home)) }

    public static func apply(to status: inout HostProviderStatus, home: URL) {
        guard status.isSignedIn, let snapshot = read(home), let minutes = snapshot.window.windowDurationMins else { return }
        status.usageObservedAt = Double(snapshot.observedAtMs) / 1000
        status.usage = [(minutes % 60 == 0 ? "\(minutes / 60)-hour" : "\(minutes)-minute", snapshot.window),
                        ("Week", snapshot.weekly)].map { name, window in
            HostUsageWindow(name: name, usedPercent: Double(window.usedPercent), resetsAt: Double(window.resetsAtMs) / 1000)
        }
    }
}
