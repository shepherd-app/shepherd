import Foundation
import ShepherdCore
import ShepherdProtocol

/// Settings as both apps draw it: its pages in order, and each row of the pages that are plain switches and choices over a
/// host's settings (Models, Agents, Tools' Configuration and Shepherd tools, Git, Pi's context, slash commands and
/// subagents). The words, order and grouping are the Mac's. Each app keeps its own navigation, saved page values, controls
/// and sizes, and draws a control for each row. Search (`SettingsCatalog+Search.swift`) reads the same rows.
public enum SettingsCatalog {
    public enum Platform: Sendable, CaseIterable {
        case mac
        /// iPhone, iPad and iPhone Duo.
        case mobile
    }

    // MARK: Pages

    public enum Page: String, CaseIterable, Hashable, Sendable {
        // The list's order, then the pages under another.
        case general, appearance, keyboard
        case pi, kestrel, muse, claude, codex, antigravity, models, agents, instructions, skills, tools, hooks
        case spaces, git, apps, fleet
        case advanced, experiments
        case profiles, slashCommands

        public var title: String {
            switch self {
            case .general: "General"
            case .appearance: "Appearance"
            case .keyboard: "Keyboard"
            case .pi: "Pi"
            case .kestrel: "Kestrel"
            case .muse: "Muse Code"
            case .claude: "Claude Code"
            case .codex: "Codex"
            case .antigravity: "Antigravity"
            case .models: "Models"
            case .agents: "Agents"
            case .instructions: "Instructions"
            case .skills: "Skills"
            case .tools: "Tools"
            case .hooks: "Hooks"
            case .spaces: "Spaces"
            case .git: "Git"
            case .apps: "Apps"
            case .fleet: "Fleet"
            case .advanced: "Advanced"
            case .experiments: "Experiments"
            case .profiles: "Profiles"
            case .slashCommands: "Slash commands"
            }
        }

        /// The page a sub-page opens from; nil for a page in the list.
        public var parent: Page? {
            switch self {
            case .profiles: .agents
            case .slashCommands: .pi
            default: nil
            }
        }

        /// Keyboard shortcuts are the Mac's.
        public func isOn(_ platform: Platform) -> Bool { self != .keyboard || platform == .mac }
    }

    /// The list's groups, in order: a nil title is a group with no label.
    public static func pageGroups(on platform: Platform) -> [(title: String?, pages: [Page])] {
        let groups: [(title: String?, pages: [Page])] = [
            (nil, [.general, .appearance, .keyboard]),
            ("Harnesses", [.pi, .kestrel, .muse, .claude, .codex, .antigravity]),
            ("Agents", [.models, .agents, .instructions, .skills, .tools, .hooks]),
            ("Work", [.spaces, .git, .apps, .fleet]),
            (nil, [.advanced, .experiments]),
        ]
        return groups.map { ($0.title, $0.pages.filter { $0.isOn(platform) }) }
    }

    // MARK: Groups

    /// A page's titled cards that hold described rows, in page order.
    public enum Group: String, CaseIterable, Identifiable, Sendable {
        case newThreads, smallJobs
        case queue, childThreads, subagentProfiles
        case configuration, shepherdTools
        case storage, newWorktrees, workDone, deleting
        /// Pi's own. Subscriptions is the accounts' card, which Subscription usage ends.
        case subscriptions, slashCommands, context, subagents

        public var id: Self { self }

        public var page: Page {
            switch self {
            case .newThreads, .smallJobs: .models
            case .queue, .childThreads, .subagentProfiles: .agents
            case .configuration, .shepherdTools: .tools
            case .storage, .newWorktrees, .workDone, .deleting: .git
            case .subscriptions, .slashCommands, .context, .subagents: .pi
            }
        }

        public var title: String {
            switch self {
            case .newThreads: "Defaults for new threads"
            case .smallJobs: "Small jobs"
            case .queue: "Queue"
            case .childThreads: "Child threads"
            case .subagentProfiles, .subagents: "Subagents"
            case .configuration: "Configuration"
            case .shepherdTools: "Shepherd tools"
            case .storage: "Storage"
            case .newWorktrees: "New worktrees"
            case .workDone: "When work is done"
            case .deleting: "Deleting a worktree agent"
            case .subscriptions: "Subscriptions"
            case .slashCommands: "Slash commands"
            case .context: "Context and tools"
            }
        }

        public var footnote: String? {
            switch self {
            case .context: "Applies on next launch."
            case .subagents: "Explicit settings and profile values override these defaults."
            default: nil
            }
        }

        /// Its rows in order, those `shown` leaves on the page.
        public func rows(_ shown: Shown = .everything) -> [Row] {
            Row.allCases.filter { $0.group == self && shown.shows($0) }
        }
    }

    /// A page's groups, in order.
    public static func groups(on page: Page) -> [Group] { Group.allCases.filter { $0.page == page } }

    // MARK: Rows

    /// What a change to a row reaches.
    public enum Reach: Sendable {
        /// The phone, tablet or Mac in hand. No row described so far does: a device's own pages (Appearance) are not here yet.
        case device
        case mac
        case everyMac
    }

    /// One row, in the order its group draws it.
    public enum Row: String, CaseIterable, Identifiable, Sendable {
        case model, thinking, speed
        case shortText, suggestedPrompts, imageDescriptions
        case sendQueued
        case threadsStartThreads, threadPlace
        case profiles
        case repoMCP
        case terminals, review, browser, designReferences, computerUse
        case worktreeStorage
        case branchFrom, fetchFirst
        case draftCommits, closeOnMerge
        case worktreeDelete
        case subscriptionUsage
        case commands
        case compactAt, trimToolOutput, deferTools, codemode, deferMCP
        case nativeSubagents, showSubagents, subagentLimit, subagentModel, subagentThinking, subagentContext

        public var id: Self { self }
        public var group: Group { facts.group }
        public var title: String { facts.title }
        /// One line under the title.
        public var hint: String? { facts.hint }
        /// What VoiceOver calls its control, and what a model picker is titled.
        public var label: String { facts.label ?? facts.title }
        /// The `HostSettings` field it, or the page it opens, changes; nil for Profiles and Worktree storage, which are files.
        public var setting: String? { facts.bundled == nil ? facts.setting : "bundledExtensions" }
        /// The `HostSettings.BundledExtension.id` it switches.
        public var bundled: String? { facts.bundled }
        /// What a host must advertise beyond `hostSettings.v1` to have it, as `HostSettingChange.capability` says.
        public var capability: String? { facts.capability }
        /// Words people search for that its title doesn't say.
        public var keywords: [String] { facts.keywords }
        /// A model or level row's words while none is chosen.
        public var unsetTitle: String { facts.unset ?? "Default" }

        /// `FleetHostSetting` decides what a fleet keeps the same. Profiles sync as files of their own.
        public var reach: Reach {
            self == .profiles || setting.flatMap(FleetHostSetting.init(rawValue:)) != nil ? .everyMac : .mac
        }

        private struct Facts {
            var group: Group
            var title: String
            var hint: String?
            var label: String?
            var setting: String?
            var bundled: String?
            var capability: String?
            var unset: String?
            var keywords: [String]

            init(_ group: Group, _ title: String, _ hint: String? = nil, label: String? = nil, setting: String? = nil,
                 bundled: String? = nil, needs capability: String? = nil, unset: String? = nil, keywords: [String] = []) {
                self.group = group
                self.title = title
                self.hint = hint
                self.label = label
                self.setting = setting
                self.bundled = bundled
                self.capability = capability
                self.unset = unset
                self.keywords = keywords
            }
        }

        private var facts: Facts {
            switch self {
            case .model:
                Facts(.newThreads, "Model", label: "Default model", setting: "defaultModel", unset: "Use the agent’s default",
                      keywords: ["claude", "gpt", "provider", "default model"])
            case .thinking:
                Facts(.newThreads, "Thinking", label: "Default thinking level", setting: "defaultThinking",
                      keywords: ["reasoning", "effort", "default thinking level"])
            case .speed:
                Facts(.newThreads, "Speed", label: "Speed for new threads", setting: "defaultServiceTier",
                      needs: RemoteProtocol.hostSettingsAgentDefaultsCapability,
                      keywords: ["fast", "fast mode", "priority", "service tier", "codex", "openai", "standard", "speed for new threads"])
            case .shortText:
                Facts(.smallJobs, "Short text", "Titles, commit messages and suggested prompts", label: "Text generation model",
                      setting: "textGenerationModel", needs: RemoteProtocol.hostSettingsTextGenerationModelCapability, unset: "Automatic",
                      keywords: ["titles and commit messages", "name", "title", "rename", "haiku", "naming", "session naming", "generate",
                                 "text generation"])
            case .suggestedPrompts:
                Facts(.smallJobs, "Suggested prompts", "Shows a next prompt in the empty composer when a turn ends",
                      setting: "promptSuggestions", needs: RemoteProtocol.hostSettingsPromptSuggestionsCapability,
                      keywords: ["suggestion", "next prompt", "follow up", "autocomplete"])
            case .imageDescriptions:
                Facts(.smallJobs, "Describe images for", "Used when a thread’s model can’t see images", label: "Image reading model",
                      setting: "visionModel", needs: RemoteProtocol.hostSettingsVisionModelCapability, unset: "Automatic",
                      keywords: ["vision", "images", "screenshots", "pictures", "describe", "multimodal", "image reading"])
            case .sendQueued:
                Facts(.queue, "Send queued messages", label: "When a turn ends, send the queue", setting: "queueDelivery",
                      keywords: ["queue", "follow-up", "one per turn", "all at once", "when a turn ends"])
            case .threadsStartThreads:
                Facts(.childThreads, "Threads can start threads", "Up to three levels", setting: "threadsStartThreads",
                      needs: RemoteProtocol.hostSettingsSubThreadsCapability,
                      keywords: ["child threads", "sub-threads", "subthreads", "agent_spawn", "spawn", "nested", "depth"])
            case .threadPlace:
                Facts(.childThreads, "Where they work", setting: "subThreadPlace", needs: RemoteProtocol.hostSettingsSubThreadsCapability,
                      keywords: ["sub-threads", "worktree", "checkout", "branch", "agent_spawn"])
            case .profiles:
                Facts(.subagentProfiles, "Profiles", needs: RemoteProtocol.hostInventoryCapability,
                      keywords: ["subagent", "children", "helpers", "agents", "scout", "reviewer", "planner", "worker"])
            case .repoMCP:
                Facts(.configuration, "Also use a repo’s .mcp.json", "When off, all repos use only the servers above",
                      setting: "mcpProjectConfig", needs: RemoteProtocol.hostSettingsV2Capability,
                      keywords: ["project", "repository", ".mcp.json"])
            case .terminals:
                Facts(.shepherdTools, "Terminals and agent tools", "Panes, notifications, loops", bundled: "panes",
                      keywords: ["panes", "notifications", "loops", "automations"])
            case .review:
                Facts(.shepherdTools, "Diff review", label: "Diff review tool", bundled: "review", keywords: ["review_diff"])
            case .browser:
                Facts(.shepherdTools, "Browser", label: "Browser tools", bundled: "browser", keywords: ["screenshots"])
            case .designReferences:
                Facts(.shepherdTools, "Design references", bundled: "designReferences", keywords: ["design_get"])
            case .computerUse:
                Facts(.shepherdTools, "Computer use", "Clicks and types in the apps you allow", setting: "computerUseEnabled",
                      needs: RemoteProtocol.computerUseExperimentCapability)
            case .worktreeStorage:
                Facts(.storage, "Worktree storage", "Inspect disk usage and review cleanup",
                      keywords: ["disk", "cleanup", "cache", "build output"])
            case .branchFrom:
                Facts(.newWorktrees, "Branch from", label: "Base branch", setting: "worktreeBase", keywords: ["git", "origin", "base branch"])
            case .fetchFirst:
                Facts(.newWorktrees, "Fetch first", label: "Fetch before creating", setting: "fetchBeforeCreating",
                      keywords: ["fetch before creating", "remote"])
            case .draftCommits:
                Facts(.workDone, "Draft commit messages", "When off, use the file list", setting: "generatePRDescriptions",
                      keywords: ["pr description", "commit"])
            case .closeOnMerge:
                Facts(.workDone, "Close the thread when its PR merges", "Deletes its worktree and branch",
                      label: "Close threads when their pull request merges", setting: "closeOnMerge",
                      needs: RemoteProtocol.hostSettingsCloseOnMergeCapability,
                      keywords: ["merged", "auto-close", "delete branch", "github", "pull request"])
            case .worktreeDelete:
                Facts(.deleting, "Worktree", "Remove still warns about unsaved work", label: "Deleting a worktree agent",
                      setting: "worktreeDeleteAction", needs: RemoteProtocol.hostSettingsV2Capability,
                      keywords: ["deleting a worktree agent", "keep", "remove", "ask", "delete"])
            case .subscriptionUsage:
                Facts(.subscriptions, "Subscription usage", "Weekly limits beside Anthropic and OpenAI Codex", bundled: "usage",
                      keywords: ["limits", "anthropic", "codex"])
            case .commands:
                Facts(.slashCommands, "Commands in the / menu", setting: "hiddenSlashCommands", needs: RemoteProtocol.hostSettingsV2Capability,
                      keywords: ["slash", "/ menu", "command", "composer"])
            case .compactAt:
                Facts(.context, "Compact at", setting: "compactAtPercent", needs: RemoteProtocol.hostSettingsAgentDefaultsCapability,
                      keywords: ["compaction", "compacting", "context window", "percent", "full", "tokens", "auto-compact"])
            case .trimToolOutput:
                Facts(.context, "Trim old tool output", label: "Trim old tool output from the model's context", bundled: "context",
                      keywords: ["tool results", "clear", "clipping", "context", "tokens", "compaction", "screenshots", "cache"])
            case .deferTools:
                Facts(.context, "Load rarely used tools on demand", label: "Defer rarely used tools", bundled: "deferTools",
                      keywords: ["tool search", "tool_search", "deferred", "defer", "tokens", "codemode"])
            case .codemode:
                Facts(.context, "Codemode", "Batch tool calls in one script", bundled: "codemode",
                      keywords: ["javascript", "script", "batch", "tools", "space"])
            case .deferMCP:
                Facts(.context, "Load MCP tools on demand", "Tool search or codemode for the servers in Tools", bundled: "mcp",
                      keywords: ["mcp servers", "tool search", "codemode"])
            case .nativeSubagents:
                Facts(.subagents, "Native subagents", bundled: "nativeSubagents", keywords: ["children", "workflows"])
            case .showSubagents:
                Facts(.subagents, "Show subagent runs", label: "Subagent display", bundled: "subagents")
            case .subagentLimit:
                Facts(.subagents, "Run at most", "Per parent, workflows included", label: "Concurrency", setting: "subagentDefaults",
                      needs: RemoteProtocol.hostSettingsV2Capability, keywords: ["parallel", "limit", "concurrency"])
            case .subagentModel:
                Facts(.subagents, "Model", label: "Subagent model", setting: "subagentDefaults",
                      needs: RemoteProtocol.hostSettingsV2Capability, unset: "Inherit parent")
            case .subagentThinking:
                Facts(.subagents, "Thinking", label: "Subagent thinking", setting: "subagentDefaults",
                      needs: RemoteProtocol.hostSettingsV2Capability, unset: "Inherit parent")
            case .subagentContext:
                Facts(.subagents, "Context", setting: "subagentDefaults", needs: RemoteProtocol.hostSettingsV2Capability)
            }
        }
    }

    /// What decides which rows a page draws now: the experiments and switches some rows wait for, and what the host offers.
    public struct Shown: Equatable, Sendable {
        var designTool = true
        var computerUse = true
        var nativeSubagents = true
        /// What the host serves, and the bundled switches it lists; nil for this Mac, which has them all.
        var capabilities: Set<String>?
        var bundled: Set<String>?

        /// Every row there is.
        public static let everything = Shown(designTool: true, computerUse: true, nativeSubagents: true)

        /// This Mac's own settings.
        public init(designTool: Bool, computerUse: Bool, nativeSubagents: Bool) {
            self.designTool = designTool
            self.computerUse = computerUse
            self.nativeSubagents = nativeSubagents
        }

        /// A host's settings, as a client reads them.
        public init(_ settings: HostSettings, on host: SettingsHost) {
            designTool = settings.designToolEnabled
            computerUse = settings.computerUseEnabled
            nativeSubagents = settings.bundledExtensions.first { $0.id == "nativeSubagents" }?.on ?? true
            capabilities = host.capabilities
            bundled = Set(settings.bundledExtensions.map(\.id))
        }

        public func shows(_ row: Row) -> Bool {
            if let needed = row.capability, let capabilities, !capabilities.contains(needed) { return false }
            if let id = row.bundled, let bundled, !bundled.contains(id) { return false }
            return switch row {
            case .designReferences: designTool
            case .computerUse: computerUse
            case .subagentLimit, .subagentModel, .subagentThinking, .subagentContext: nativeSubagents
            default: true
            }
        }
    }

    // MARK: Choices

    public static let thinkingChoices: [(ThinkingLevel, String)] = ThinkingLevel.allCases.map { ($0, $0.title) }
    public static let speedChoices: [(ServiceTier, String)] = ServiceTier.allCases.map { ($0, $0.title) }
    public static let queueChoices: [(NativeQueueMode, String)] = [(.oneAtATime, "One per turn"), (.all, "All at once")]
    public static let threadPlaceChoices: [(SpawnPlace, String)] = [(.checkout, "Same checkout"), (.worktree, "New worktree")]
    public static let branchChoices: [(HostSettings.WorktreeBase, String)] = [(.fresh, "Remote default"), (.head, "Current branch")]
    public static let worktreeDeleteChoices: [(HostSettings.WorktreeDeleteAction, String)] =
        [(.ask, "Ask"), (.keepWorktree, "Keep"), (.removeWorktree, "Remove")]
    public static let compactAtChoices: [(Int?, String)] =
        [(nil, Row.compactAt.unsetTitle)] + HostSettings.compactAtChoices.map { ($0, "\($0)%") }
    public static let subagentThinkingChoices: [(ThinkingLevel?, String)] =
        [(nil, Row.subagentThinking.unsetTitle)] + ThinkingLevel.allCases.map { ($0, $0.title) }
    public static let subagentContextChoices: [(HostSettings.SubagentDefaults.Context, String)] = [(.fresh, "Fresh"), (.fork, "Fork")]

    // MARK: Slash commands

    /// Slash commands' own rows are the host's commands; these are its other words.
    public static let noCommands = "No commands yet"
    public static let noCommandsHint = "pi lists its commands when an agent starts, so they appear once one is running."
    public static let commandsFootnote = "Off removes a command from the / menu and refuses it if typed."

    // MARK: Which Mac

    /// A client's line over a host's rows, while it is paired with several Macs: which one they change, and which rows change
    /// every Mac of its fleet. It names every row under it that differs, those that open a page too. `extensions` is whether the
    /// page also draws the host's extensions below, whose switches a fleet shares (`FleetExtensionsSource`). `sharing` is whether
    /// the host is in a fleet with another Mac (`ClientFleet.sharing`); nil while it hasn't said, when the line claims only that Mac.
    public static func reachLine(_ groups: [Group], shown: Shown = .everything, extensions: Bool = false, host: String, sharing: Bool?) -> String? {
        let rows = groups.flatMap { $0.rows(shown) }
        if rows.isEmpty { return nil }
        if sharing == nil { return "The settings below change \(host)." }
        let every = rows.filter { $0.reach == .everyMac }.map(\.title) + (extensions ? [extensionsTitle] : [])
        let one = rows.filter { $0.reach != .everyMac }.map(\.title)
        if every.isEmpty || sharing == false { return "The settings below change \(host) only." }
        if one.isEmpty { return "The settings below change every Mac in \(host)’s fleet." }
        func except(_ titles: [String]) -> String {
            let plural = titles.count > 1 || [Row.profiles.title, extensionsTitle].contains(titles[0])
            return "except \(titles.formatted(.list(type: .and))), which \(plural ? "change" : "changes")"
        }
        return every.count <= one.count
            ? "The settings below change \(host), \(except(every)) every Mac in its fleet."
            : "The settings below change every Mac in \(host)’s fleet, \(except(one)) \(host) only."
    }

    /// The section of a host's own extensions, on Pi (Tools on a host that predates `harnesses.v1`).
    public static let extensionsTitle = "Extensions"
}
