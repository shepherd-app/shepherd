import Foundation

/// A Shepherd feature every harness shares in principle (Settings ▸ Agents, Hooks, a space's page), which a harness may
/// not run yet. Settings says so beside the feature while such a harness is on.
public enum HarnessFeature: String, CaseIterable, Sendable {
    case hooks, subagentProfiles

    /// How a sentence names it ("Subagent profiles aren’t on Kestrel yet").
    public var title: String {
        switch self {
        case .hooks: "hooks"
        case .subagentProfiles: "subagent profiles"
        }
    }
}

/// Which harness lacks which Shepherd feature: the one place Settings asks, on the Mac, iPhone and iPad. Until a harness
/// reports its own capabilities (on `AgentHarness` and `HostSettings.Harness`), this list is it.
public enum HarnessSupport {
    /// Pi runs every Shepherd feature, and so does Kestrel: its hooks are the host's (`KestrelHooks`) and so are its
    /// subagents (`HostChildren`). A harness this build doesn't know is assumed to have them, so Settings never names one it
    /// can't speak for. A harness that lacks one names it here.
    public static func missing(_ feature: HarnessFeature, harness id: String) -> Bool {
        id == "claude" && feature == .hooks
    }

    /// The features `harness` lacks, in a stable order.
    public static func missing(harness id: String) -> [HarnessFeature] {
        HarnessFeature.allCases.filter { missing($0, harness: id) }
    }

    /// The names of the harnesses switched on that lack `feature`, in the rows' order.
    public static func lacking(_ feature: HarnessFeature, among harnesses: [HostSettings.Harness]) -> [String] {
        harnesses.filter { $0.on && missing(feature, harness: $0.id) }.map(\.name)
    }

    /// "Not on Kestrel yet" (or "Not on Kestrel or Codex yet") while a harness that lacks `feature` is on; nil otherwise.
    public static func note(_ feature: HarnessFeature, among harnesses: [HostSettings.Harness]) -> String? {
        let names = lacking(feature, among: harnesses)
        guard !names.isEmpty else { return nil }
        return "Not on \(names.formatted(.list(type: .or))) yet"
    }

    /// What a harness's page says it lacks: "Subagent profiles aren’t on Kestrel yet."; nil when it lacks nothing.
    public static func gapSentence(harness: HostSettings.Harness) -> String? {
        let features = missing(harness: harness.id).map(\.title)
        guard let first = features.first else { return nil }
        let list = features.formatted(.list(type: .and))
        let sentence = list.prefix(1).uppercased() + list.dropFirst()
        return "\(sentence) \(features.count == 1 && !first.hasSuffix("s") ? "isn’t" : "aren’t") on \(harness.name) yet."
    }

    /// The footnote on a harness's own page other than pi's: what it shares of Shepherd, then what it lacks ("Codex uses
    /// Shepherd’s instructions, skills, tools and MCP servers. Hooks aren’t on Codex yet." for a harness that lacked them).
    public static func pageFootnote(harness: HostSettings.Harness) -> String? {
        guard harness.id != "pi" else { return nil }
        if harness.id == "claude" { return gapSentence(harness: harness) }
        return (["\(harness.name) uses Shepherd’s instructions, skills, tools and MCP servers."] + [gapSentence(harness: harness)].compactMap { $0 })
            .joined(separator: " ")
    }
}
