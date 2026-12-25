import Foundation
import ShepherdProtocol

/// Settings ▸ Claude Code as its processes read it: a file in Shepherd's Claude Code home, so a running thread's adapter
/// sees a change before its next turn. An empty one is what Shepherd does without the settings.
struct ClaudeOptions: Equatable {
    var values: [String: String] = [:]

    private static func file(_ root: URL) -> URL { root.appendingPathComponent("shepherd-options.json") }
    private static func windowsFile(_ root: URL) -> URL { root.appendingPathComponent("shepherd-model-windows.json") }
    private static func modelsFile(_ root: URL) -> URL { root.appendingPathComponent("shepherd-effort-models.json") }

    static func read(root: URL) -> ClaudeOptions {
        guard let data = try? Data(contentsOf: file(root)),
              let values = try? JSONDecoder().decode([String: String].self, from: data) else { return ClaudeOptions() }
        return ClaudeOptions(values: values)
    }

    static func write(_ all: HarnessSettings.Values, root: URL) throws {
        let values = all["claude"] ?? [:]
        guard values != read(root: root).values else { return }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try PiHome.write(JSONSerialization.data(withJSONObject: values, options: .sortedKeys), to: file(root), mode: 0o600)
    }

    static func effortModels(root: URL) -> [String] {
        (try? Data(contentsOf: modelsFile(root))).flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
    }

    static func saveEffortModels(_ models: [String], root: URL) {
        guard let data = try? JSONEncoder().encode(models) else { return }
        try? PiHome.write(data, to: modelsFile(root), mode: 0o600)
    }

    /// The largest window any turn in this home reported for `model`, so a new thread's first message has one.
    static func window(of model: String, root: URL) -> Int? { windows(root)[model] }

    static func saveWindow(_ window: Int, of model: String, root: URL) {
        var all = windows(root)
        guard window > all[model] ?? 0 else { return }
        all[model] = window
        guard let data = try? JSONEncoder().encode(all) else { return }
        try? PiHome.write(data, to: windowsFile(root), mode: 0o600)
    }

    private static func windows(_ root: URL) -> [String: Int] {
        (try? Data(contentsOf: windowsFile(root))).flatMap { try? JSONDecoder().decode([String: Int].self, from: $0) } ?? [:]
    }

    private func value(_ option: String) -> String { HarnessSettings.value("claude", option, in: ["claude": values]) }
    private func isOn(_ option: String) -> Bool { value(option) == HarnessSetting.on }

    var answerStyle: String? {
        let style = value(HarnessSettings.Option.answerStyle)
        return style == HarnessSetting.unset ? nil : style
    }

    var thinkingSummaries: Bool { isOn(HarnessSettings.Option.thinkingSummaries) }
    var webAccess: Bool { isOn(HarnessSettings.Option.webAccess) }
    var memory: Bool { isOn(HarnessSettings.Option.memory) }
    var commitCredit: Bool { isOn(HarnessSettings.Option.commitCredit) }

    /// Claude Code 2.1.354 starts compacting this far under `autoCompactWindow`: the room it keeps for the reply and a margin.
    private static let compactionReserve = 33_000

    /// `autoCompactWindow` that starts compaction at the chosen share of the model's window, which Claude Code takes no
    /// lower than 100,000; nil for Default, or until a turn has said what the window is.
    func compactWindow(modelWindow: Int?) -> Int? {
        guard let share = Int(value(HarnessSettings.Option.compactAt)), let modelWindow else { return nil }
        return max(100_000, modelWindow * share / 100 + Self.compactionReserve)
    }

    /// Either variable set to anything turns its report off.
    var privacyEnvironment: [String: String] {
        isOn(HarnessSettings.Option.usageData) ? [:] : ["DISABLE_TELEMETRY": "1", "DISABLE_ERROR_REPORTING": "1"]
    }
}
