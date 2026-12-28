import Foundation
import ShepherdCore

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

/// A job Settings ▸ Models gives a model of its own, done outside any thread (Small jobs).
public enum HarnessJob: String, CaseIterable, Sendable {
    /// Titles, commit messages and suggested prompts (`TextGeneration`).
    case shortText
    /// Describing pictures for a model that can't see them (shepherd-vision, `KestrelLaunch.context`).
    case imageReading
}

/// Which harness lacks which Shepherd feature: the one place Settings asks, on the Mac, iPhone and iPad. Until a harness
/// reports its own capabilities (on `AgentHarness` and `HostSettings.Harness`), this list is it.
public enum HarnessSupport {
    /// Every harness shares the host's goals and subagents, and its hooks but for the events `skipped` names. A harness this build doesn't know is assumed to have them, so Settings never names one it can't speak for.
    public static func missing(_ feature: HarnessFeature, harness id: String) -> Bool {
        feature == .hooks && partialHooks.contains(id)
    }

    /// Whether the host can have `harness` do `job`. Unlike a feature, one this build doesn't know can't: each needs a way to
    /// ask it for one reply outside a thread.
    public static func does(_ job: HarnessJob, harness id: String) -> Bool {
        switch (job, id) {
        case (.shortText, "pi"), (.shortText, "kestrel"), (.imageReading, "pi"), (.imageReading, "kestrel"): true
        default: false
        }
    }

    /// The harnesses that run some hooks but not all of them.
    private static let partialHooks: Set<String> = ["antigravity", "codex"]

    private static let compaction: Set<HookEvent> = [.preCompact, .postCompact]
    private static let tools: Set<HookEvent> = [.preToolUse, .permissionRequest, .postToolUse]

    /// What `harness` can't run. A harness this build doesn't know runs everything.
    private static func skipped(harness id: String) -> Set<HookEvent> {
        switch id {
        case "antigravity": tools.union(compaction)
        default: []
        }
    }

    /// Whether `harness` runs hooks on `event`.
    public static func runs(_ event: HookEvent, harness id: String) -> Bool {
        !skipped(harness: id).contains(event)
    }

    /// Which hooks the harnesses that are on leave out, for Settings ▸ Hooks; nil when they run them all.
    public static func hooksGap(among harnesses: [HostSettings.Harness]) -> String? {
        let gaps = harnesses.filter(\.on).compactMap { hooksGap($0) }
        return gaps.isEmpty ? nil : gaps.joined(separator: " ")
    }

    private static func hooksGap(_ harness: HostSettings.Harness) -> String? {
        switch harness.id {
        case "antigravity":
            "On \(harness.name), hooks before and after tools and on compaction don’t run, so they block nothing there."
        case "codex":
            "On \(harness.name), hooks before and after tools miss text typed into a running command and Codex’s own web and tool "
                + "search, and nothing runs after a failed patch, MCP or Shepherd tool."
        default: nil
        }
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
    /// Hooks are only ever partly missing, so theirs reads "Partly on Antigravity".
    public static func note(_ feature: HarnessFeature, among harnesses: [HostSettings.Harness]) -> String? {
        let names = lacking(feature, among: harnesses)
        guard !names.isEmpty else { return nil }
        if feature == .hooks {
            return "Partly on \(names.formatted(.list(type: .or)))"
        }
        return "Not on \(names.formatted(.list(type: .or))) yet"
    }

    /// What a harness's page says it lacks: "Subagent profiles aren’t on Kestrel yet."; nil when it lacks nothing.
    public static func gapSentence(harness: HostSettings.Harness) -> String? {
        // A harness that runs some hooks has its own words for the rest.
        let partial = hooksGap(harness)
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

extension ModelListing {
    /// This listing with only the harnesses that can do `job` and their models: what that job's setting offers.
    public func offering(_ job: HarnessJob) -> ModelListing {
        var listing = self
        listing.models.removeAll { !HarnessSupport.does(job, harness: AgentEngine.parse($0).engine.rawValue) }
        listing.newThreadModels?.removeAll { !HarnessSupport.does(job, harness: AgentEngine.parse($0).engine.rawValue) }
        listing.enabledHarnesses?.removeAll { !HarnessSupport.does(job, harness: $0) }
        listing.failedHarnesses?.removeAll { !HarnessSupport.does(job, harness: $0) }
        listing.harnessProblems = listing.harnessProblems?.filter { HarnessSupport.does(job, harness: $0.key) }
        return listing
    }
}
