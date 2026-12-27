import Foundation

/// The gates an adapter holds for the host (`set_input_gate`, `set_settle_gate`, `set_tool_gate`): whether the host asked
/// for each, and what resumes the run once it answers. Not thread-safe: the owner's lock or loop guards it.
struct AdapterGates {
    typealias Frame = [String: Any]
    typealias Resume = (Frame) throws -> Void

    static func contextText(_ rows: [Frame]) -> [String] {
        rows.compactMap { $0["context"] as? Bool == false ? nil : $0["content"] as? String }
    }

    var tool = false, results = false, input = false, settle = false
    let timeout: TimeInterval
    private var held = [String: (type: String, expires: Date, resume: Resume)]()

    init(timeout: TimeInterval = TimeInterval(KestrelLaunch.hostToolTimeout)) {
        self.timeout = timeout
    }

    /// What `clear_queue` gives back of the person's messages held behind a gate, by how each was sent. The host matches a
    /// steer to its own record, pictures and all, so each is answered only after that reply.
    static func reclaimed(_ messages: [Frame]) -> (steering: [String], followUp: [String]) {
        let typed = messages.filter { $0["type"] as? String == "prompt" }
        func words(steers: Bool) -> [String] {
            typed.filter { ($0["streamingBehavior"] as? String == "steer") == steers }.compactMap { $0["message"] as? String }
        }
        return (words(steers: true), words(steers: false))
    }

    /// A helper's results, which ride with what sends a run back. They go to the model as a report, never as part of the
    /// person's words that carry the run on.
    static func isHelperReport(_ row: Frame) -> Bool { row["customType"] as? String == "shepherd-child" }

    var isEmpty: Bool { held.isEmpty }
    /// When the oldest gate runs out of time, for an owner with a loop of its own.
    var deadline: Date? { held.values.map(\.expires).min() }

    /// Takes the host's `set_*_gate`; false for another command.
    mutating func enable(_ command: Frame) -> Bool {
        let enabled = command["enabled"] as? Bool == true
        switch command["type"] as? String {
        case "set_tool_gate":
            tool = enabled
            results = enabled && command["results"] as? Bool == true
        case "set_input_gate": input = enabled
        case "set_settle_gate": settle = enabled
        default: return false
        }
        return true
    }

    /// Holds a new gate: `request` goes to the host.
    mutating func ask(_ kind: String, _ fields: Frame, now: Date = Date(),
                      resume: @escaping Resume) -> (id: String, request: Frame) {
        let id = UUID().uuidString
        held[id] = (kind + "_response", now.addingTimeInterval(timeout), resume)
        return (id, fields.merging(["type": kind + "_request", "id": id]) { $1 })
    }

    /// What `command` resumes; nil for a late answer or one that answers nothing.
    mutating func take(answer command: Frame) -> Resume? {
        guard let id = command["id"] as? String, held[id]?.type == command["type"] as? String else { return nil }
        return take(id)
    }

    mutating func take(_ id: String) -> Resume? { held.removeValue(forKey: id)?.resume }

    mutating func takeAll() -> [Resume] {
        defer { held.removeAll() }
        return held.values.map(\.resume)
    }

    mutating func takeExpired(now: Date) -> [Resume] {
        held.filter { $0.value.expires <= now }.keys.sorted().compactMap { take($0) }
    }

    /// A thread note for a hook that never answered, so its silence isn't mistaken for a decision.
    func timeoutNote(_ what: String) -> Frame {
        ["customType": "shepherd.hook.timeout", "context": false, "display": true,
         "content": "Shepherd's hooks didn't answer \(what) within \(limit)."]
    }

    /// "5 minutes", "2 hours" or "7 days".
    var limit: String {
        let minutes = max(1, Int((timeout / 60).rounded()))
        let (count, unit) = minutes < 120 ? (minutes, "minute") : minutes < 48 * 60 ? (minutes / 60, "hour") : (minutes / 1440, "day")
        return "\(count) \(unit)\(count == 1 ? "" : "s")"
    }
}
