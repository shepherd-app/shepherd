import SwiftUI
import ShepherdUI
import ShepherdProtocol

// Settings search (MobileSettings): over page and row titles, like the Mac's. A hit opens its
// page; row hits can't deep-link to the row, so they open the page too.

enum SettingsSearch {
    private static let piInstructions = ["APPEND_SYSTEM.md", "System prompt", "History", "Restore", "Save"]

    /// The row titles each page draws, as it draws them on a host with harnesses (SplitPhone): pi's own settings on Pi,
    /// Shepherd's on Tools and Agents.
    static let rows: [SettingsPage: [String]] = [
        .general: ["Questions and approvals", "Failures", "Finished work",
                   "Only when I’m away from my Mac", "Live Activities",
                   "Muted threads", "Send from"],
        .appearance: ["System", "Light", "Dark", "Edited files"],
        .models: ["Model", "Thinking", "Speed",
                  "Text generation model", "Image reading model"],
        .agents: ["Send queued messages", "Threads can start threads", "Where they work",
                  "Profiles", "New profile", "Restore defaults"],
        .instructions: ["Shepherd’s AGENTS.md", "History", "Restore", "Save"],
        .skills: ["Installed", "Update", "Updating", "Add from repo", "Search skills.sh",
                  "View on skills.sh", "Use it", "Show in the / menu", "Update automatically",
                  "Repository", "SKILL.md", "Select all new", "Install"],
        .tools: ["MCP servers", "Add server", "Also use a repo’s .mcp.json", "Shepherd tools",
                 "Terminals and agent tools", "Diff review", "Browser", "Design references"],
        .pi: piInstructions + ["Pi", "Subscriptions", "Sign in", "Sign out", "Switch accounts at a limit", "Use", "Subscription usage",
              "API keys", "Add an API key", "Custom providers", "Extensions", "Add from Git", "Commands in the / menu",
              "Compact at", "Trim old tool output", "Load rarely used tools on demand", "Codemode", "Load MCP tools on demand",
              "Native subagents", "Show subagent runs", "Run at most", "Model", "Thinking", "Context"],
        .claude: ["Claude Code", "Subscriptions", "Sign in", "Sign out", "API keys", "Add an API key"],
        .muse: ["Muse Code", "Subscription", "Sign in with Meta", "Sign out", "Usage limits", "API keys", "Add API key"],
        .kestrel: ["Kestrel", "Subscriptions", "Sign in with ChatGPT", "Sign in", "Sign out",
                   "API keys", "Add an API key", "Remove"],
        .hooks: ["Add hook", "Sources", "When", "Command",
                 "Time limit", "Matches", "Runs", "Output", "Shown in the thread",
                 "While it runs", "Show", "Status while it runs", "Delete hook",
                 ".claude/settings.json", ".codex/hooks.json"],
        .spaces: ["Spaces", "Instructions", "Skills", "Prompt templates", "MCP servers", "Subagent profiles",
                  "Harness settings", "Context and tools", "Extensions", "Organize spaces"],
        .git: ["Base branch", "Fetch first", "Draft commit messages",
               "Worktree storage", "Close threads when their pull request merges", "Worktree"],
        .apps: ["Run", "Stop", "Restart", "Output", "Command", "Folder", "Quick action", "Agents can start it"],
        .fleet: ["Macs", "Add a Mac", "Phones and tablets", "Add a device",
                 "Threads can send work to other Macs", "Room"],
        .advanced: ["Share diagnostics"],
        .experiments: ["Suggested instructions", "Goals", "Orchestrators", "Design tool",
                       "Computer use", "Automations", "Waiting", "Learn from", "Thread groups", "Projects", "Dictation",
                       "Open Instructions"],
    ]

    /// What a page draws on a host that predates `harnesses.v1`, where it differs: the providers stay on Models, and Agents
    /// and Tools keep pi's settings.
    static let legacyRows: [SettingsPage: [String]] = [
        .pi: piInstructions,
        .models: ["Model", "Thinking", "Speed", "Text generation model", "Image reading model",
                  "Sign in", "Subscriptions", "Switch accounts at a limit", "Use",
                  "API keys", "Add an API key", "Custom providers"],
        .agents: ["Send queued messages", "Threads can start threads", "Where they work",
                  "Compact at", "Concurrency", "Subagent context", "Subagent thinking",
                  "Profiles", "New profile", "Restore defaults"],
        .tools: ["MCP servers", "Add server", "Also use a repo’s .mcp.json",
                 "Commands in the / menu", "Built in", "Use them",
                 "Extensions", "Add from Git"],
    ]

    /// Words a row is found by besides its title, where people search for one its title doesn't say.
    static let keywords: [String: [String]] = [
        "Profiles": ["subagent"],
        "Send queued messages": ["When a turn ends, send the queue"],
        "Threads can start threads": ["Child threads"],
        "Sources": ["Files a Mac reads hooks from"],
        ".claude/settings.json": ["Read Claude Code hooks", "settings.local.json", "read hooks"],
        ".codex/hooks.json": ["Read Codex hooks", "config.toml", "read hooks"],
        "Harness settings": [".shepherd", "Pi settings"],
        "Context and tools": ["settings.json", "codemode", "compaction"],
        "Fetch first": ["Fetch before creating"],
        "Worktree": ["Deleting a worktree agent"],
        "Waiting": ["Waiting for you"],
    ]

    /// The line under a hit that needs one (SplitPhoneSearch): what a harness that is on doesn't run yet, or where a space's
    /// row is.
    static func note(for row: String, on page: SettingsPage, harnesses: [HostSettings.Harness]) -> String? {
        switch (page, row) {
        case (.agents, "Profiles"): HarnessSupport.note(.subagentProfiles, among: harnesses)
        case (.spaces, "Subagent profiles"): "In each space"
        default: nil
        }
    }

    /// The pages with a hit, each with its matching rows (empty when only the page's title did). Pi can offer instructions even
    /// without harnesses; without one, Models keeps the providers and Agents and Tools pi's settings.
    /// `harnessLayout` is whether the settings host draws pages that way (`SettingsStore.harnessLayout`).
    static func hits(for query: String, showsHooks: Bool, showsHarnesses: Bool = true, harnessLayout: Bool? = nil,
                     showsPi: Bool? = nil, showsMuse: Bool = false) -> [(page: SettingsPage, rows: [String])] {
        let harnessLayout = harnessLayout ?? showsHarnesses
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        return SettingsPage.allCases.compactMap { page in
            guard page != .muse || showsMuse else { return nil }
            guard page != .hooks || showsHooks else { return nil }
            guard page != .pi || (showsPi ?? showsHarnesses), (page != .kestrel && page != .claude) || showsHarnesses else { return nil }
            // Models keeps the providers only where no host offers harnesses (Pi would list them); Agents and Tools follow the settings host.
            let legacy = page == .models || page == .pi ? !showsHarnesses : !harnessLayout
            let pageRows = (legacy ? legacyRows[page] : nil) ?? rows[page, default: []]
            let rows = pageRows.filter { row in
                row.localizedCaseInsensitiveContains(query) || keywords[row, default: []].contains { $0.localizedCaseInsensitiveContains(query) }
            }
            guard page.title.localizedCaseInsensitiveContains(query) || !rows.isEmpty else { return nil }
            return (page, rows)
        }
    }
}

/// The matching pages with their matching rows, each opening its page (beside the iPad's list, filling the
/// open one); or that nothing matched.
struct SettingsSearchResults: View {
    let hits: [(page: SettingsPage, rows: [String])]
    /// Settings ▸ Harnesses' rows, for what a harness that is on doesn't run yet.
    var harnesses: [HostSettings.Harness] = []
    let pad: Bool
    let selection: SettingsSelection
    let open: (SettingsPage, String?) -> Void

    var body: some View {
        if hits.isEmpty {
            SettingsFootnote("No settings match.")
        } else {
            ForEach(hits, id: \.page) { page, rows in
                SettingsSection(page.title) {
                    SettingsCard {
                        if rows.isEmpty {
                            Button { open(page, nil) } label: {
                                SettingsRow(page.title, chevron: !pad, selected: pad && selection.isSelected(page))
                            }
                            .buttonStyle(.shRow(radius: 0))
                        } else {
                            ForEach(rows, id: \.self) { row in
                                Button { open(page, row) } label: {
                                    SettingsRow(row, subtitle: SettingsSearch.note(for: row, on: page, harnesses: harnesses), chevron: !pad,
                                                selected: pad && selection.isSelected(page, row: row))
                                }
                                .buttonStyle(.shRow(radius: 0))
                            }
                        }
                    }
                }
            }
        }
    }
}
