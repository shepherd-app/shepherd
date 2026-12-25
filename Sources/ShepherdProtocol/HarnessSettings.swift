import Foundation

// The settings each harness's page in Settings adds for that harness alone: one typed list for the Mac, iPhone, iPad and the host.
// A value is a string (a switch's is "on" or "off"), kept by harness id and then option id, and only what a person changed is
// kept, so a missing value is the default, which is what Shepherd does without the setting. Nothing is shared between harnesses.

/// One setting of one harness.
public struct HarnessSetting: Hashable, Sendable, Identifiable {
    /// The cards a harness page draws them in, in page order.
    public enum Group: CaseIterable, Sendable {
        case behavior, context, permissions, limits, privacy
    }

    /// When a change reaches a thread.
    public enum Applies: Sendable {
        case nextMessage, afterRestart, newThreads, newAndRestarted
    }

    public struct Choice: Hashable, Sendable {
        public let value: String
        public let title: String
    }

    public enum Control: Hashable, Sendable {
        case toggle
        case menu([Choice])
    }

    public static let on = "on"
    public static let off = "off"
    /// A menu's value for "as the harness ships", which passes nothing on.
    public static let unset = "default"

    /// `AgentEngine`'s id.
    public let harness: String
    public let option: String
    public let group: Group
    public let title: String
    public let subtitle: String?
    public let control: Control
    public let defaultValue: String
    public let applies: Applies
    /// Words people search for that its title doesn't say.
    public let keywords: [String]

    public var id: String { "\(harness).\(option)" }

    /// Kept in Shepherd's pi `settings.json`, which pi reads itself, and not in the preferences.
    public var isPiFile: Bool { harness == "pi" && HarnessSettings.piFileOptions.contains(option) }

    /// A fleet keeps it the same on every Mac: Kestrel's copies of the two it shared with Pi (`FleetHostSetting`), and Pi's
    /// retries, which sync with its `settings.json`.
    public var syncsAcrossFleet: Bool { harness == "kestrel" || (harness == "pi" && option == HarnessSettings.Option.retries) }

    public func accepts(_ value: String) -> Bool {
        switch control {
        case .toggle: value == Self.on || value == Self.off
        case .menu(let choices): choices.contains { $0.value == value }
        }
    }

    /// A menu's words for `value`; a value this version doesn't offer (a newer app's, or a hand edit) shows as it is.
    public func title(of value: String) -> String {
        if case .menu(let choices) = control, let choice = choices.first(where: { $0.value == value }) { return choice.title }
        return value
    }

    /// What the menu or switch shows: the stored value, else the default.
    public func shown(in values: HarnessSettings.Values) -> String { values[harness]?[option] ?? defaultValue }

    /// What the host passes on: the stored value when this version offers it, else the default.
    public func value(in values: HarnessSettings.Values) -> String {
        values[harness]?[option].flatMap { accepts($0) ? $0 : nil } ?? defaultValue
    }

    public func isOn(in values: HarnessSettings.Values) -> Bool { value(in: values) == Self.on }
}

public enum HarnessSettings {
    /// Harness id to option id to value: what a person changed.
    public typealias Values = [String: [String: String]]

    public enum Option {
        public static let answerStyle = "answerStyle"
        public static let thinkingSummaries = "thinkingSummaries"
        public static let webAccess = "webAccess"
        public static let memory = "memory"
        public static let commitCredit = "commitCredit"
        public static let compactAt = "compactAt"
        public static let trimToolOutput = "trimToolOutput"
        public static let askFirst = "askFirst"
        public static let commandTimeLimit = "commandTimeLimit"
        public static let retries = "retries"
        public static let responseTimeout = "responseTimeout"
        public static let cacheWarming = "cacheWarming"
        public static let shareForTraining = "shareForTraining"
        public static let usageData = "usageData"
    }

    static let piFileOptions: Set<String> = [Option.retries, Option.responseTimeout, Option.cacheWarming]

    public static func settings(of harness: String) -> [HarnessSetting] { all.filter { $0.harness == harness } }

    public static func setting(_ harness: String, _ option: String) -> HarnessSetting? {
        all.first { $0.harness == harness && $0.option == option }
    }

    /// The value a harness runs with: what was chosen, else the default. Empty for a setting there isn't.
    public static func value(_ harness: String, _ option: String, in values: Values) -> String {
        setting(harness, option)?.value(in: values) ?? ""
    }

    /// A setting an earlier build offered and this one doesn't, which an app may still send or have stored: the host
    /// takes the change and does nothing. Claude Code moves a command past its limit to the background and can't be
    /// told to stop it, so it has no Command time limit.
    public static func isRetired(_ harness: String, _ option: String) -> Bool {
        harness == "claude" && option == Option.commandTimeLimit
    }

    /// `values` with one setting changed. Nil or the default removes it; everything else is left as it was,
    /// so what a newer app wrote survives.
    public static func changing(_ values: Values, harness: String, option: String, to value: String?) -> Values {
        var values = values
        var own = values[harness] ?? [:]
        own[option] = value == setting(harness, option)?.defaultValue ? nil : value
        values[harness] = own.isEmpty ? nil : own
        return values
    }

    /// One card of a harness's page.
    public struct Section: Identifiable, Sendable {
        public let group: HarnessSetting.Group
        public let rows: [HarnessSetting]
        public var id: HarnessSetting.Group { group }
        public var title: String { HarnessSettings.title(of: group) }
        public var footnote: String? { HarnessSettings.footnote(of: rows) }
    }

    /// The harness's cards in page order, limited to `groups` when a page places them apart.
    public static func sections(of harness: String, in groups: [HarnessSetting.Group] = HarnessSetting.Group.allCases) -> [Section] {
        let rows = settings(of: harness)
        return groups.compactMap { group in
            let own = rows.filter { $0.group == group }
            return own.isEmpty ? nil : Section(group: group, rows: own)
        }
    }

    /// Whether the person turned on Ask before acting for this harness.
    public static func asksFirst(_ harness: String, in values: Values) -> Bool {
        value(harness, Option.askFirst, in: values) == HarnessSetting.on
    }

    /// Whether Ask before acting is on for any harness: what a thread one of those started goes by.
    public static func anyAsksFirst(in values: Values) -> Bool { values.keys.contains { asksFirst($0, in: values) } }

    public static func title(of group: HarnessSetting.Group) -> String {
        switch group {
        case .behavior: "Behavior"
        case .context: "Context"
        case .permissions: "Permissions"
        case .limits: "Limits"
        case .privacy: "Privacy"
        }
    }

    /// The line under a harness's card: when its rows take effect.
    public static func footnote(of rows: [HarnessSetting]) -> String? {
        guard let first = rows.first else { return nil }
        let line = switch first.applies {
        case .nextMessage: "Applies from the next message."
        case .afterRestart: "Applies after the thread restarts."
        case .newThreads: "Applies to new threads."
        case .newAndRestarted: "Applies to new threads and restarted threads."
        }
        if rows.contains(where: { $0.option == Option.shareForTraining }) { return line + " Sharing changes affect later content only." }
        // Codex is handed its share of one model's window as a thread starts, and takes no other until the next start.
        if rows.contains(where: { $0.harness == "codex" && $0.option == Option.compactAt }) { return line + " Restart again after changing models." }
        // Claude Code's Memory shares a card with rows the next message takes.
        if first.applies != .newThreads, let later = rows.first(where: { $0.applies == .newThreads }) {
            return line + " \(later.title) applies to new threads."
        }
        return line
    }

    // MARK: The list

    private static func toggle(_ harness: String, _ option: String, _ group: HarnessSetting.Group, _ title: String, _ subtitle: String?,
                               _ defaultOn: Bool, _ applies: HarnessSetting.Applies, _ keywords: [String] = []) -> HarnessSetting {
        HarnessSetting(harness: harness, option: option, group: group, title: title, subtitle: subtitle, control: .toggle,
                       defaultValue: defaultOn ? HarnessSetting.on : HarnessSetting.off, applies: applies, keywords: keywords)
    }

    private static func menu(_ harness: String, _ option: String, _ group: HarnessSetting.Group, _ title: String, _ subtitle: String?,
                             _ choices: [(String, String)], _ defaultValue: String, _ applies: HarnessSetting.Applies,
                             _ keywords: [String] = []) -> HarnessSetting {
        HarnessSetting(harness: harness, option: option, group: group, title: title, subtitle: subtitle,
                       control: .menu(choices.map { .init(value: $0.0, title: $0.1) }), defaultValue: defaultValue,
                       applies: applies, keywords: keywords)
    }

    private static let unset = [(HarnessSetting.unset, "Default")]
    private static let verbosity = unset + [("low", "Brief"), ("medium", "Medium"), ("high", "Detailed")]
    private static let shares = unset + HostSettings.compactAtChoices.map { (String($0), "\($0)%") }
    /// Claude Code and Codex compact by themselves before 90% of a window, so they aren't offered it.
    private static let sharesUnderNinety = unset + HostSettings.compactAtChoices.filter { $0 < 90 }.map { (String($0), "\($0)%") }

    private static let styleWords = ["verbosity", "output style", "brief", "detailed"]
    private static let compactWords = ["compaction", "context window", "percent", "tokens", "auto-compact"]
    private static let askWords = ["permissions", "approval", "approve", "sandbox", "full access"]
    private static let usageWords = ["telemetry", "analytics", "privacy"]

    public static let all: [HarnessSetting] = pi + kestrel + claude + codex + muse + antigravity

    private static let pi: [HarnessSetting] = [
        menu("pi", Option.answerStyle, .behavior, "Answer style", "ChatGPT-plan models only. Longer answers use more of your plan",
             verbosity, HarnessSetting.unset, .nextMessage, styleWords),
        menu("pi", Option.commandTimeLimit, .limits, "Command time limit", "Stops a command the agent gave no timeout",
             [("300", "5 minutes"), ("1200", "20 minutes"), ("3600", "60 minutes")], "1200", .newAndRestarted, ["timeout", "bash"]),
        menu("pi", Option.retries, .limits, "Automatic retries", "Retries can cost more. A space can override this",
             [("0", "Off"), ("1", "1"), ("3", "3"), ("5", "5"), ("10", "10")], "3", .newAndRestarted, ["retry", "overloaded", "error"]),
        menu("pi", Option.responseTimeout, .limits, "Model response timeout", "How long to wait on a silent connection",
             [("60000", "1 minute"), ("300000", "5 minutes"), ("900000", "15 minutes"), ("1800000", "30 minutes")], "300000",
             .newAndRestarted, ["idle", "stall", "hang"]),
        menu("pi", Option.cacheWarming, .limits, "Keep prompt cache warm",
             "Makes small paid requests. Between turns spends money on idle threads",
             [("off", "Off"), ("streaming", "While working"), ("idle", "Also between turns")], "streaming", .newAndRestarted,
             ["cache warming", "cost"]),
    ]

    private static let kestrel: [HarnessSetting] = [
        menu("kestrel", Option.compactAt, .context, "Compact at", "A higher share can cost more",
             shares, HarnessSetting.unset, .newThreads, compactWords),
        toggle("kestrel", Option.trimToolOutput, .context, "Trim old tool output", "Off can cost more", true, .newThreads,
               ["tool results", "context", "tokens"]),
    ]

    private static let claude: [HarnessSetting] = [
        menu("claude", Option.answerStyle, .behavior, "Answer style", "Explanatory and Learning write more and use more of your plan",
             unset + ["Concise", "Explanatory", "Proactive", "Learning"].map { ($0, $0) }, HarnessSetting.unset, .nextMessage, styleWords),
        toggle("claude", Option.thinkingSummaries, .behavior, "Thinking summaries", "Show a summary of Claude's thinking",
               false, .nextMessage, ["reasoning"]),
        toggle("claude", Option.webAccess, .behavior, "Web access", "Search and read web pages. Commands can still use the network",
               true, .nextMessage, ["search", "fetch", "internet"]),
        toggle("claude", Option.memory, .behavior, "Memory", "Keeps notes between threads. You can't view them in Shepherd",
               false, .newThreads, ["auto memory", "remember"]),
        toggle("claude", Option.commitCredit, .behavior, "Commit and PR credit", "Adds Claude's attribution to commits and pull requests",
               true, .nextMessage, ["co-authored-by", "attribution"]),
        menu("claude", Option.compactAt, .context, "Compact at", "A higher share uses your plan faster",
             sharesUnderNinety, HarnessSetting.unset, .nextMessage, compactWords),
        toggle("claude", Option.usageData, .privacy, "Send usage data", "To Anthropic. Off may also hide some new features",
               true, .nextMessage, usageWords),
    ]

    private static let codex: [HarnessSetting] = [
        menu("codex", Option.answerStyle, .behavior, "Answer style", "Longer answers use more of your plan",
             verbosity, HarnessSetting.unset, .afterRestart, styleWords),
        menu("codex", Option.thinkingSummaries, .behavior, "Thinking summaries", "How much of Codex's thinking to summarize",
             unset + [("none", "Off"), ("auto", "Auto"), ("concise", "Concise"), ("detailed", "Detailed")], HarnessSetting.unset,
             .afterRestart, ["reasoning"]),
        menu("codex", Option.webAccess, .behavior, "Web access", "Default is Live with full access. Live pages can carry hidden instructions",
             unset + [("disabled", "Off"), ("live", "Live")], HarnessSetting.unset, .afterRestart, ["search", "internet"]),
        toggle("codex", Option.memory, .behavior, "Memory", "Keeps notes between threads and uses your plan. No viewer in Shepherd",
               false, .afterRestart, ["memories", "remember"]),
        menu("codex", Option.compactAt, .context, "Compact at", "A higher share uses your plan faster",
             sharesUnderNinety, HarnessSetting.unset, .afterRestart, compactWords),
        toggle("codex", Option.askFirst, .permissions, "Ask before acting", "Threads work in a sandbox and ask to go outside it",
               false, .afterRestart, askWords),
        toggle("codex", Option.usageData, .privacy, "Send usage data", "Analytics to OpenAI", true, .afterRestart, usageWords),
    ]

    private static let muse: [HarnessSetting] = [
        toggle("muse", Option.webAccess, .behavior, "Web access", "Search and read web pages. Commands can still use the network",
               true, .afterRestart, ["search", "fetch", "internet"]),
        toggle("muse", Option.askFirst, .permissions, "Ask before acting", "Asks before running commands or fetching web pages",
               false, .afterRestart, askWords),
        toggle("muse", Option.shareForTraining, .privacy, "Share sessions for training",
               "Meta trains on your code. On gives a subscription more usage", false, .afterRestart, ["contributor", "privacy"]),
        toggle("muse", Option.usageData, .privacy, "Send usage data", "Usage events to Meta", true, .afterRestart, usageWords),
    ]

    private static let antigravity: [HarnessSetting] = [
        menu("antigravity", Option.compactAt, .context, "Compact at", "A higher share uses your plan faster",
             shares, HarnessSetting.unset, .afterRestart, compactWords),
        toggle("antigravity", Option.askFirst, .permissions, "Ask before acting",
               "Also follows the allow and deny rules in your own Antigravity", false, .afterRestart, askWords),
    ]
}
