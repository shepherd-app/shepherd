import Darwin
import Foundation
import ShepherdProtocol

/// Only a CLI rate_limit_event can describe a subscription window. Token counts and API
/// charges cannot. The profile generation fences late events from a signed-out thread.
struct ClaudeUsage: Codable {
    struct Observation: Codable {
        let window: HostUsageWindow
        let observedAt: Double
    }
    var generation = UUID()
    var readings: [String: Observation] = [:]

    private static func withSnapshot<T>(_ home: URL, _ body: (inout Self) throws -> T) throws -> T {
        let lock = open(home.appendingPathComponent("usage.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(lock) }
        guard flock(lock, LOCK_EX) == 0 else { throw CocoaError(.fileWriteUnknown) }
        let file = home.appendingPathComponent("subscription-usage.json")
        let old = try? Data(contentsOf: file)
        var snapshot = old.flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? Self()
        let result = try body(&snapshot)
        let data = try JSONEncoder().encode(snapshot)
        if data != old { try PiHome.write(data, to: file, mode: 0o600) }
        return result
    }

    static func generation(home: URL) throws -> UUID { try withSnapshot(home) { $0.generation } }
    static func clear(home: URL) throws { try withSnapshot(home) { $0 = Self() } }

    static func observe(_ event: [String: Any], environment: [String: String] = ProcessInfo.processInfo.environment,
                        now: Double = Date().timeIntervalSince1970) {
        guard event["type"] as? String == "rate_limit_event", environment["ANTHROPIC_API_KEY"] == nil,
              let path = environment["HOME"], let generation = environment["SHEPHERD_CLAUDE_USAGE"],
              let info = event["rate_limit_info"] as? [String: Any],
              let type = info["rateLimitType"] as? String,
              let reading = reading(info, now: now) else { return }
        try? withSnapshot(URL(fileURLWithPath: path)) { state in
            guard state.generation.uuidString == generation, (state.readings[type]?.observedAt ?? 0) < now else { return }
            state.readings[type] = reading
        }
    }

    /// `get_usage` windows: utilization is 0 to 100 and resets_at is ISO 8601.
    static func record(_ limits: [String: Any], home: URL, generation: UUID, now: Double) {
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        var fresh = [String: Observation]()
        for (type, name) in names {
            guard let window = limits[type] as? [String: Any],
                  let number = window["utilization"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  (0...100).contains(number.doubleValue), let text = window["resets_at"] as? String,
                  let date = parser.date(from: text) ?? plain.date(from: text) else { continue }
            let reset = date.timeIntervalSince1970
            guard reset > now, reset <= now + 8 * 86400 else { continue }
            fresh[type] = Observation(window: .init(name: name, usedPercent: number.doubleValue, resetsAt: reset), observedAt: now)
        }
        try? withSnapshot(home) { state in
            guard state.generation == generation else { return }
            for (type, reading) in fresh where (state.readings[type]?.observedAt ?? 0) < now { state.readings[type] = reading }
        }
    }

    /// When Shepherd last asked Claude Code, so Settings doesn't start a CLI on every redraw.
    static func lastObserved(home: URL) -> Double? {
        (try? withSnapshot(home) { $0.readings.values.map(\.observedAt).max() }) ?? nil
    }

    private static let names = [("five_hour", "5-hour"), ("seven_day", "Week"),
                                ("seven_day_opus", "Opus week"), ("seven_day_sonnet", "Sonnet week")]

    static func reading(_ info: [String: Any], now: Double) -> Observation? {
        guard let type = info["rateLimitType"] as? String, let name = names.first(where: { $0.0 == type })?.1,
              let number = info["utilization"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              (0...1).contains(number.doubleValue), let reset = info["resetsAt"] as? Double,
              reset.isFinite, reset > now, reset <= now + 8 * 86400 else { return nil }
        return Observation(window: .init(name: name, usedPercent: number.doubleValue * 100, resetsAt: reset), observedAt: now)
    }

    static func current(home: URL, now: Double = Date().timeIntervalSince1970) -> [Observation] {
        (try? withSnapshot(home) { state in
            names.compactMap { state.readings[$0.0] }.filter { ($0.window.resetsAt ?? 0) > now }
        }) ?? []
    }
}
