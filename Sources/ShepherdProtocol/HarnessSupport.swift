import Foundation

/// A Shepherd feature every harness shares in principle (Settings ▸ Agents, Hooks, a space's page), which a harness may
/// not run yet. Settings says so beside the feature while such a harness is on.
public enum HarnessFeature: String, CaseIterable, Sendable {
    case hooks, subagentProfiles, goals

    /// How a sentence names it ("Subagent profiles aren’t on Kestrel yet").
    public var title: String {
        switch self {
        case .hooks: "hooks"
        case .subagentProfiles: "subagent profiles"
        case .goals: "goals"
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
        switch (id, feature) {
        case ("muse", .hooks), ("muse", .goals): true
        default: false
        }
    }

    /// Whether `harness` runs hooks on `event`. Muse Code runs only the ones the host fires from a thread's own events; the
    /// rest need gates that hold the run, which the Muse adapter doesn't have.
    public static func runs(_ event: HookEvent, harness id: String) -> Bool {
        guard id == "muse" else { return true }
        return switch event {
        case .sessionStart, .sessionEnd, .preCompact, .postCompact, .notification: true
        default: false
        }
    }

    /// Which hooks Muse Code leaves out, for Settings ▸ Hooks while it is on; nil otherwise.
    public static func hooksGap(among harnesses: [HostSettings.Harness]) -> String? {
        harnesses.first { $0.on && $0.id == "muse" }.map { hooksGap(name: $0.name) }
    }

    private static func hooksGap(name: String) -> String {
        "On \(name), only thread start, thread end, compaction and notification hooks run. "
            + "Hooks on messages, tools, stopping and subagents don’t run, so they block nothing there."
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
    /// Muse Code runs some hooks, so theirs reads "Partly on Muse Code".
    public static func note(_ feature: HarnessFeature, among harnesses: [HostSettings.Harness]) -> String? {
        let names = lacking(feature, among: harnesses)
        guard !names.isEmpty else { return nil }
        if feature == .hooks, let muse = harnesses.first(where: { $0.on && $0.id == "muse" }), names == [muse.name] {
            return "Partly on \(muse.name)"
        }
        return "Not on \(names.formatted(.list(type: .or))) yet"
    }

    /// What a harness's page says it lacks: "Subagent profiles aren’t on Kestrel yet."; nil when it lacks nothing.
    public static func gapSentence(harness: HostSettings.Harness) -> String? {
        // Muse Code runs some hooks, so theirs has its own words.
        let partial = harness.id == "muse" ? hooksGap(name: harness.name) : nil
        let features = missing(harness: harness.id).filter { partial == nil || $0 != .hooks }.map(\.title)
        guard let first = features.first else { return partial }
        let list = features.formatted(.list(type: .and))
        let sentence = list.prefix(1).uppercased() + list.dropFirst()
        let rest = "\(sentence) \(features.count == 1 && !first.hasSuffix("s") ? "isn’t" : "aren’t") on \(harness.name) yet."
        return [partial, rest].compactMap { $0 }.joined(separator: " ")
    }

    /// The footnote on a harness's own page other than pi's: what it shares of Shepherd, then what it lacks ("Codex uses
    /// Shepherd’s instructions, skills, tools and MCP servers. Hooks aren’t on Codex yet." for a harness that lacked them).
    public static func pageFootnote(harness: HostSettings.Harness) -> String? {
        guard harness.id != "pi" else { return nil }
        return (["\(harness.name) uses Shepherd’s instructions, skills, tools and MCP servers."] + [gapSentence(harness: harness)].compactMap { $0 })
            .joined(separator: " ")
    }
}
