import Foundation
import ShepherdProtocol

// What Settings search finds on each page: the described rows, as the page draws them now, and a small list for what is not
// described yet (accounts, MCP servers, Hooks, Skills, a device's own settings). A row in one of those lists is one the app draws.

extension SettingsCatalog {
    /// A row the search can find: its page, its title, and the other words it is found by.
    public struct Entry: Hashable, Sendable {
        public let page: Page
        public let title: String
        public let keywords: [String]
        /// The described row it is; nil for one from a page's own list.
        public let row: Row?

        public func matches(_ query: String) -> Bool {
            title.localizedCaseInsensitiveContains(query) || keywords.contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    private enum Part {
        case group(Group)
        case row(String, [String] = [])
        /// A harness's own cards (`HarnessSettings`).
        case options(String, [HarnessSetting.Group] = HarnessSetting.Group.allCases)
    }

    /// What a page draws, in order. `olderHost` is a client's page for a host that predates `harnesses.v1`: the accounts are on
    /// Models, and Agents and Tools hold pi's rows. On a client a sub-page's rows are found under its parent, as it has no
    /// other place for them. `accountsOnPi` is whether such a host's accounts are on Pi after all: another paired Mac has
    /// harnesses, so Models doesn't draw them.
    public static func entries(on page: Page, for platform: Platform, shown: Shown = .everything, olderHost: Bool = false,
                               accountsOnPi: Bool = false) -> [Entry] {
        let parts = platform == .mac ? macParts(page) : olderHost ? olderMobileParts(page, accountsOnPi: accountsOnPi) : mobileParts(page)
        return parts.flatMap { part -> [Entry] in
            switch part {
            case .group(let group):
                group.rows(shown).map { Entry(page: page, title: $0.title, keywords: $0.keywords, row: $0) }
            case .row(let title, let keywords):
                [Entry(page: page, title: title, keywords: keywords, row: nil)]
            case .options(let harness, let groups):
                if shown.capabilities?.contains(RemoteProtocol.hostSettingsHarnessOptionsCapability) == false {
                    []
                } else {
                    HarnessSettings.sections(of: harness, in: groups).flatMap { section in
                        section.rows.map { Entry(page: page, title: $0.title, keywords: $0.keywords + [section.title], row: nil) }
                    }
                }
            }
        }
    }

    /// The groups a client's page for a host that predates `harnesses.v1` draws: pi's are on Agents and Tools.
    public static func olderHostGroups(on page: Page) -> [Group] {
        switch page {
        case .agents: [.queue, .childThreads, .subagentProfiles, .context, .subagents]
        case .tools: [.configuration, .shepherdTools, .subscriptions, .slashCommands]
        case .pi: []
        default: groups(on: page)
        }
    }

    // MARK: The Mac

    private static func macParts(_ page: Page) -> [Part] {
        switch page {
        case .general:
            [.row("Keep agents running", ["quit", "login items", "background"]),
             .row("Turn finished", ["banner", "notification", "alert", "notify", "finished"]),
             .row("Open files in", ["editor", "xcode", "zed", "vs code", "textedit", "links"]), .row("By file type"),
             .row("Channel", ["beta", "nightly", "sparkle", "update channel"]), .row("Check automatically", ["updates", "sparkle"]),
             .row("Version", ["check for updates"])]
        case .appearance:
            [.row("Mode", ["dark", "light", "color", "shepherd design", "theme"]), .row("Sidebar rows", ["row height", "comfortable"]),
             .row("Density", ["compact", "spacing"]), .row("Text size", ["font", "zoom", "scale"]), .row("Sidebar width"),
             .row("Organize by", ["spaces", "activity", "folders", "sidebar style", "tree"]), .row("Keep idle threads", ["archive", "idle"]),
             .row("Edited files", ["review", "changes", "diff", "undo"]), .row("Font", ["ghostty", "monospace", "terminal", "font family"]),
             .row("Size", ["terminal", "font size"]), .row("Shell", ["zsh", "bash", "fish", "terminal"])]
        case .keyboard:
            // Every shortcut is a row; "Shortcuts" stands for them.
            [.row("Shortcuts", ["hotkey", "keybinding", "chord"]), .row("Send and steer now", ["steer", "queue"]), .row("Reset all")]
        case .kestrel:
            [.row("Kestrel", ["engine", "agent", "harness", "swift"]), .row("Subscriptions"),
             .row("OpenAI", ["ChatGPT", "login", "sign in", "sign out"]), .row("Google Cloud", ["Gemini", "login", "sign in"]),
             .row("API keys", ["Anthropic", "Kimi", "DeepSeek"]), .row("Add an API key"), .options("kestrel")]
        case .claude:
            [.row("Claude Code", ["engine", "agent", "harness", "Anthropic", "install", "update"]),
             .row("Subscriptions", ["login", "sign in", "sign out"]), .row("API keys"), .row("Add an API key"), .options("claude")]
        case .codex:
            [.row("Codex", ["engine", "agent", "harness", "OpenAI", "install", "full access"]), .row("Subscription", ["usage", "limits", "login"]),
             .row("Sign in with ChatGPT"), .row("Sign out"), .row("API keys"), .row("Add API key"), .options("codex")]
        case .antigravity:
            [.row("Antigravity", ["engine", "agent", "harness", "Google", "Gemini", "agy", "install"]),
             .row("Google", ["login", "account", "full access"]), .row("Sign in with Google"), .options("antigravity")]
        case .muse:
            [.row("Muse Code", ["engine", "agent", "harness", "Meta", "install"]), .row("Subscription", ["usage", "limits", "login"]),
             .row("Sign in with Meta"), .row("Sign out"), .row("API keys"), .row("Add API key"), .options("muse")]
        case .pi:
            [.row("Pi", ["engine", "agent", "harness"]),
             .row("Subscriptions", ["login", "log in", "sign in", "oauth", "subscription", "auth.json", "claude", "chatgpt", "copilot",
                                    "sign out", "expired"]),
             .row("Anthropic"), .row("OpenAI Codex"), .row("GitHub Copilot"), .row("xAI"), .row("Kimi"), .row("Radius"), .group(.subscriptions),
             .row("API keys", ["api key", "key", "environment", "variable", "auth.json", "sign out"]),
             .row("Add an API key", ["groq", "mistral", "openrouter", "deepseek"]),
             .row("Add a provider", ["sign-in extension", "provider extension", "custom sign-in"]),
             .row("Custom providers", ["models.json", "ollama", "gateway"]),
             .row("Extensions", ["sign-in extension", "provider extension", "oauth", "git", "add extension", "full access", "switch on",
                                 "didn't load"]),
             .group(.slashCommands),
             .row("APPEND_SYSTEM.md", ["instructions", "system prompt", "override", "history", "restore", "undo"]),
             .options("pi", [.behavior]), .group(.context), .options("pi", [.limits]), .group(.subagents),
             .row("Shepherd’s pi", ["shepherd's pi", "version", "engine", "home", "folder", "pi"]), .row("Models")]
        case .models, .agents, .git:
            groups(on: page).map { .group($0) }
        case .instructions:
            [.row("AGENTS.md", ["system prompt", "how you work", "context"]), .row("History", ["restore", "undo"])]
        case .skills:
            [.row("Installed", ["SKILL.md", ".agents", "agent skills", "imported", "copied", ".shepherd"]),
             .row("Browse skills.sh", ["directory", "search", "install"]), .row("Add from repo", ["github", "git", "folder"]),
             .row("Show in the / menu", ["slash", "command", "composer"]), .row("Update automatically", ["update", "upgrade"])]
        case .tools:
            [.row("Add server", ["remote", "local", "url", "command", "stdio", "http", "sse", "mcp", "servers", "connectors"]),
             .row("Import…", ["claude desktop", "cursor", "vs code", "paste json", "mcpServers"]),
             .group(.configuration), .group(.shepherdTools)]
        case .hooks:
            [.row("Add hook", ["PreToolUse", "PostToolUse", "Stop", "SessionStart", "UserPromptSubmit", "matcher", "command", "hooks.json"]),
             .row("Yours"), .row(".claude/settings.json", ["claude code", "read hooks"]), .row(".codex/hooks.json", ["config.toml", "read hooks"])]
        case .spaces:
            [.row("Add space", ["folders", "directory", "space settings"]), .row("Instructions", ["AGENTS.md", "APPEND_SYSTEM.md"]), .row("Skills"),
             .row("Prompt templates", ["slash", "commands", ".shepherd/prompts"]), .row("MCP servers"), .row("Subagent profiles"),
             .row("Browser", ["site cookies"]), .row("Hooks"),
             .row("Context and tools", [".shepherd", "settings.json", "codemode", "harness settings"]), .row("Extensions")]
        case .apps:
            [.row("Add app", ["dev server", "storybook", "simulator", "command", "apps.json", "package.json", "script"]), .row("On this Mac"),
             .row("Run", ["stop", "running", "start", "localhost", "port"]), .row("Show as a quick action")]
        case .fleet:
            [.row("Auto"), .row("Threads can send work to other Macs"), .row("On battery"), .row("Uncommitted changes"),
             .row("Ignored files", [".env", "node_modules", "build caches", "exclude"]),
             .row("Macs", ["pair", "code", "bonjour", "peers", "machines", "lan"]), .row("Add a Mac", ["pair", "code", "6 digit"]),
             .row("Join a fleet", ["code", "address", "pair"]),
             .row("Phones and tablets", ["iphone", "ipad", "phone", "tablet", "client", "token", "remote", "devices"]),
             .row("Add a device", ["qr", "code", "pair", "scan"]), .row("Revoke"), .row("Listener", ["port", "serve", "remote"])]
        case .advanced:
            [.row("Share diagnostics", ["telemetry", "privacy", "errors", "crash", "performance", "memory"]),
             .row("Workspace state", ["state.json"]), .row("Extension socket"),
             .row("Confirmations you skipped", ["don't ask again", "confirm", "dialog", "skipped"]), .row("All settings", ["reset", "defaults"])]
        case .experiments:
            [.row("Suggested instructions", ["lessons", "learned"]), .row("Waiting"), .row("Learn from", ["threads", "loops", "automations"]),
             .row("Can suggest for"), .row("Instruction files"), .row("Design tool", ["designs", "boards", "mockups"]), .row("Goals"),
             .row(projectsExperiment, ["coordinate", "project work", "new project"]),
             .row(orchestratorsExperiment, ["team", "subthreads", "manage", "dispatch", "delegate", "orchestrator"]),
             .row("Thread groups", ["sidebar", "group threads"]),
             .row("Computer use", ["apps", "click", "type", "control", "desktop", "permissions"]),
             .row("Allowed apps", ["accessibility", "screen recording", "permissions"]),
             .row("Screen capture", ["screenshot", "record", "annotate", "draw", "mark up", "capture"]),
             .row("Dictation", ["microphone", "speech", "voice", "transcribe"])]
        case .profiles:
            [.row("New profile", ["children", "helpers", "profiles", "agents", "Markdown"]),
             .row("Restore defaults", ["scout", "reviewer", "planner", "worker"]), .row("Folder", ["where they live", "directory"])]
        case .slashCommands:
            [.row("Off", ["slash", "/ menu", "command", "composer", "hide", "hidden", "turn off", "turned off", "switch", "disabled"]),
             .row("Extensions", ["registerCommand", "pi extensions"]), .row("Prompt templates", ["prompts", "templates", "argument-hint"]),
             .row("Skills", ["skill:", "SKILL.md"])]
        }
    }

    /// Experiments has one of these two, as the host says (Orchestrators replaced Projects).
    public static let projectsExperiment = "Projects"
    public static let orchestratorsExperiment = "Orchestrators"

    // MARK: iPhone, iPad and Duo

    private static let profileActions: [Part] = [.row("New profile"), .row("Restore defaults")]
    private static let mcpServers: [Part] = [.row("MCP servers"), .row("Add server")]
    private static let extensions: [Part] = [.row("Extensions"), .row("Add from Git")]
    private static let piInstructions: [Part] = [.row("APPEND_SYSTEM.md"), .row("System prompt addendum"), .row("History"), .row("Restore"), .row("Save")]
    private static let providers: [Part] = [.row("Subscriptions"), .row("Sign in"), .row("Sign out"), .row("Switch accounts at a limit"), .row("Use")]
    private static let providerKeys: [Part] = [.row("API keys"), .row("Custom providers"), .row("Add an API key"), .row("Add a provider")]

    private static func mobileParts(_ page: Page) -> [Part] {
        switch page {
        case .general:
            [.row("Questions and approvals"), .row("Failures"), .row("Finished work"), .row("Only when I’m away from my Mac"),
             .row("Live Activities"), .row("Muted threads"), .row("Send from")]
        case .appearance:
            [.row("System"), .row("Light"), .row("Dark"), .row("Edited files")]
        case .keyboard, .profiles, .slashCommands:
            []
        case .models, .git:
            groups(on: page).map { .group($0) }
        case .agents:
            groups(on: page).map { .group($0) } + profileActions
        case .tools:
            mcpServers + groups(on: page).map { .group($0) }
        case .pi:
            [.row("Pi")] + providers + [.group(.subscriptions)] + providerKeys + extensions + [.group(.slashCommands)] + piInstructions
                + [.options("pi", [.behavior]), .group(.context), .options("pi", [.limits]), .group(.subagents)]
        case .kestrel:
            [.row("Kestrel"), .row("Subscriptions"), .row("Sign in with ChatGPT"), .row("Sign in"), .row("Sign out"), .row("API keys"),
             .row("Add an API key"), .row("Remove"), .options("kestrel")]
        case .claude:
            [.row("Claude Code"), .row("Subscriptions"), .row("Sign in"), .row("Sign out"), .row("API keys"), .row("Add an API key"), .row("Remove"), .options("claude")]
        case .codex:
            [.row("Codex"), .row("Subscription"), .row("Sign in with ChatGPT"), .row("Sign out"), .row("API keys"), .row("Add an API key"), .row("Remove"),
             .options("codex")]
        case .antigravity:
            [.row("Antigravity", ["agy", "Gemini", "harness"]), .row("Google", ["account", "full access"]), .row("Sign in with Google"), .options("antigravity")]
        case .muse:
            [.row("Muse Code"), .row("Subscription"), .row("Sign in with Meta"), .row("Sign out"), .row("API keys"), .row("Add API key"), .row("Remove"),
             .options("muse")]
        case .instructions:
            [.row("AGENTS.md"), .row("History"), .row("Restore"), .row("Save")]
        case .skills:
            [.row("Installed"), .row("Update"), .row("Updating"), .row("Add from repo"), .row("Search skills.sh"), .row("View on skills.sh"),
             .row("Use it"), .row("Skills in the / menu"), .row("Repository"), .row("SKILL.md"), .row("Select all new"), .row("Install")]
        case .hooks:
            [.row("Add hook"), .row("Sources", ["Files a Mac reads hooks from"]), .row("When"), .row("Saved in"), .row("Matcher"), .row("Command"),
             .row("Time limit"), .row("Matches"), .row("Runs"), .row("Output"), .row("Shown in the thread"), .row("While it runs"),
             .row("Status while it runs"), .row("Delete hook"),
             .row(".claude/settings.json", ["Read Claude Code hooks", "settings.local.json", "read hooks"]),
             .row(".codex/hooks.json", ["Read Codex hooks", "config.toml", "read hooks"])]
        case .spaces:
            [.row("Organize spaces"), .row("Instructions"), .row("Skills"), .row("Prompt templates"), .row("MCP servers"), .row("Subagent profiles"),
             .row("Harness settings", [".shepherd", "Pi settings"]), .row("Context and tools", ["settings.json", "codemode", "compaction"]),
             .row("Extensions")]
        case .apps:
            [.row("Run"), .row("Stop"), .row("Restart"), .row("Output"), .row("Opens"), .row("Command"), .row("Folder"), .row("Quick action"),
             .row("Agents can start it")]
        case .fleet:
            [.row("Macs"), .row("Add a Mac"), .row("Send work"), .row("Forget this Mac")]
        case .advanced:
            [.row("Share diagnostics")]
        case .experiments:
            [.row("Suggested instructions"), .row("Waiting", ["Waiting for you"]), .row("Dictation"), .row("Goals"), .row(orchestratorsExperiment),
             .row(projectsExperiment), .row("Design tool"), .row("Computer use"), .row("Thread groups"), .row("Learn from"), .row("Threads"),
             .row("Loops"), .row("Open Instructions")]
        }
    }

    private static func olderMobileParts(_ page: Page, accountsOnPi: Bool) -> [Part] {
        switch page {
        case .pi: piInstructions + (accountsOnPi ? providers + providerKeys : [])
        case .models: providers + providerKeys + groups(on: page).map { .group($0) }
        case .agents: olderHostGroups(on: page).map { .group($0) } + profileActions
        case .tools: mcpServers + [.group(.configuration), .group(.shepherdTools), .group(.subscriptions)] + extensions + [.group(.slashCommands)]
        default: mobileParts(page)
        }
    }
}
