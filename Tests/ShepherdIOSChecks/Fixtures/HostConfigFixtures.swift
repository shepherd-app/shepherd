import UIKit
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

// Settings for a host's configuration, changed from the phone (`hostSettings.v2`,
// `hostConfig.v1`): Experiments per host, Subagent defaults, MCP servers and their editor, a
// subagent profile's editor, and Sign-in with saved accounts. Every screen only reads; the
// fixture host refuses any change.
extension FixtureCatalog {
    static var hostConfig: [FixtureScreen] {
        [
            FixtureScreen(name: "settings-experiments-hosts", hosts: FixtureData.configuredHosts(), routes: [.settings(.experiments)], tab: .settings),
            // Settings ▸ Harnesses: Pi (its switch, the providers that moved from Models) and Kestrel (its switch, its own subscriptions
            // and keys); Studio has Kestrel on.
            FixtureScreen(name: "settings-pi", hosts: FixtureData.configuredHosts(), routes: [.settings(.pi)], tab: .settings),
            // Pi's Limits, the last of its cards, where a menu's longest value has the least room.
            FixtureScreen(name: "settings-pi-options", hosts: FixtureData.configuredHosts(), routes: [.settings(.pi)], tab: .settings,
                          prepare: { _ in await FixtureData.scrollToEnd() }),
            FixtureScreen(name: "settings-kestrel", hosts: FixtureData.configuredHosts(), routes: [.settings(.kestrel)], tab: .settings),
            FixtureScreen(name: "settings-claude", hosts: FixtureData.configuredHosts(claude: true), routes: [.settings(.claude)], tab: .settings),
            FixtureScreen(name: "settings-claude-missing", hosts: FixtureData.configuredHosts(claude: false), routes: [.settings(.claude)], tab: .settings),
            FixtureScreen(name: "settings-muse", hosts: FixtureData.configuredHosts(muse: FixtureData.museSignedOut),
                          routes: [.settings(.muse(host: FixtureData.studio))], tab: .settings,
                          verify: { _ in
                              let hidden = SettingsSearch.hits(for: "Muse Code", showsHooks: true).isEmpty
                              let shown = SettingsSearch.hits(for: "Muse Code", showsHooks: true, showsMuse: true).map(\.page)
                              let route = SettingsPage.harness(.muse).route(host: FixtureData.studio)
                              FixtureCheck.report(hidden && shown == [.muse] && route == .muse(host: FixtureData.studio)
                                  ? "FIXTURE CHECK ok: Muse settings follow the offering Mac"
                                  : "FIXTURE CHECK FAILED: Muse settings visibility or route")
                          }),
            FixtureScreen(name: "settings-muse-check-failed", hosts: FixtureData.configuredHosts(muse: [
                .init(id: "meta", name: "Meta", badge: "Subscription", auth: .checkFailed,
                      problem: "Couldn’t access Muse Code accounts. Update Muse Code on the host and try again."),
                .init(id: "meta-api", name: "Meta", badge: "API key", auth: .apiKey)
            ]), routes: [.settings(.muse(host: nil))], tab: .settings),
            FixtureScreen(name: "settings-muse-signed-in", hosts: FixtureData.configuredHosts(muse: FixtureData.museSignedIn),
                          routes: [.settings(.muse(host: nil))], tab: .settings),
            // Codex: signed out, signed in with its usage (the key would replace it), too old and not installed on the host.
            FixtureScreen(name: "settings-codex", hosts: FixtureData.configuredHosts(codex: FixtureData.codexSignedOut),
                          routes: [.settings(.codex(host: FixtureData.studio))], tab: .settings),
            FixtureScreen(name: "settings-codex-signed-in", hosts: FixtureData.configuredHosts(codex: FixtureData.codexSignedIn),
                          routes: [.settings(.codex(host: nil))], tab: .settings),
            FixtureScreen(name: "settings-codex-missing", hosts: FixtureData.configuredHosts(codex: [], codexNote: "Not installed"),
                          routes: [.settings(.codex(host: nil))], tab: .settings),
            FixtureScreen(name: "settings-codex-old",
                          hosts: FixtureData.configuredHosts(codex: [], codexNote: "0.140.0, needs 0.154.0"),
                          routes: [.settings(.codex(host: nil))], tab: .settings),
            // A harness's own cards, further down its page than the first screen reaches.
            FixtureScreen(name: "settings-muse-options", hosts: FixtureData.configuredHosts(muse: FixtureData.museSignedOut),
                          routes: [.settings(.muse(host: FixtureData.studio))], tab: .settings,
                          prepare: { _ in await FixtureData.scrollToEnd() }),
            FixtureScreen(name: "settings-codex-options", hosts: FixtureData.configuredHosts(codex: FixtureData.codexSignedOut),
                          routes: [.settings(.codex(host: FixtureData.studio))], tab: .settings,
                          prepare: { _ in await FixtureData.scrollToEnd() }),
            // Settings ▸ Antigravity on Studio: on and signed in, signed out, too old and not installed.
            FixtureScreen(name: "settings-antigravity", hosts: FixtureData.configuredHosts(antigravity: FixtureData.antigravity(.signedIn)),
                          routes: [.settings(.antigravity(host: FixtureData.studio))], tab: .settings,
                          verify: { _ in
                              let hidden = SettingsSearch.hits(for: "Antigravity", showsHooks: true).isEmpty
                              let shown = SettingsSearch.hits(for: "Antigravity", showsHooks: true, showsAntigravity: true).map(\.page)
                              let route = SettingsPage.harness(.antigravity).route(host: FixtureData.studio)
                              FixtureCheck.report(hidden && shown == [.antigravity] && route == .antigravity(host: FixtureData.studio)
                                  ? "FIXTURE CHECK ok: Antigravity settings follow the offering Mac"
                                  : "FIXTURE CHECK FAILED: Antigravity settings visibility or route")
                          }),
            FixtureScreen(name: "settings-antigravity-signed-out",
                          hosts: FixtureData.configuredHosts(antigravity: FixtureData.antigravity(.notSignedIn)),
                          routes: [.settings(.antigravity(host: nil))], tab: .settings),
            FixtureScreen(name: "settings-antigravity-too-old",
                          hosts: FixtureData.configuredHosts(antigravity: FixtureData.antigravity(.notSignedIn, problem:
                              "Antigravity 1.4.8 is too old. Update it to 1.6.1 or later.")),
                          routes: [.settings(.antigravity(host: nil))], tab: .settings),
            FixtureScreen(name: "settings-antigravity-missing",
                          hosts: FixtureData.configuredHosts(antigravity: FixtureData.antigravity(.notSignedIn, problem:
                              AntigravityPresentation.notInstalled)),
                          routes: [.settings(.antigravity(host: nil))], tab: .settings),
            // Kestrel signed in to OpenAI, one key saved and one from the environment.
            FixtureScreen(name: "settings-kestrel-signed-in", hosts: FixtureData.configuredHosts(kestrel: FixtureData.kestrelSignedIn),
                          routes: [.settings(.kestrel)], tab: .settings),
            // A host that predates `harnesses.v1` (or `harnessAccounts.v1`): the providers stay on Models; Kestrel says it can't sign in here.
            FixtureScreen(name: "settings-models-older-host", hosts: FixtureData.configuredHosts(without: [RemoteProtocol.harnessesCapability]),
                          routes: [.settings(.models)], tab: .settings),
            FixtureScreen(name: "settings-kestrel-older-host", hosts: FixtureData.configuredHosts(without: [RemoteProtocol.harnessAccountsCapability]),
                          routes: [.settings(.kestrel)], tab: .settings),
            FixtureScreen(name: "settings-agents-subagents", hosts: FixtureData.configuredHosts(), routes: [.settings(.agents)], tab: .settings),
            // Agents' foot: the Subagents card ends with Profiles, which opens them.
            FixtureScreen(name: "settings-agents-profiles", hosts: FixtureData.configuredHosts(), routes: [.settings(.agents)], tab: .settings,
                          prepare: { _ in await TriggerFlowCheck.scrollDown(holding: nil) }),
            FixtureScreen(name: "settings-mcp", hosts: FixtureData.configuredHosts(), routes: [.settings(.tools)], tab: .settings),
            // Tools' foot (SplitTools): how the agent uses the servers, and Shepherd's tools for every harness.
            FixtureScreen(name: "settings-tools-shepherd", hosts: FixtureData.inFleet(FixtureData.configuredHosts()), routes: [.settings(.tools)], tab: .settings,
                          prepare: { _ in await TriggerFlowCheck.scrollDown(holding: nil) }),
            // A host that predates `harnesses.v1` keeps pi's extensions and switches on Tools and Agents.
            FixtureScreen(name: "settings-tools-older-host", hosts: FixtureData.configuredHosts(without: [RemoteProtocol.harnessesCapability]),
                          routes: [.settings(.tools)], tab: .settings, prepare: { _ in await TriggerFlowCheck.scrollDown(holding: nil) }),
            FixtureScreen(name: "settings-agents-older-host", hosts: FixtureData.configuredHosts(without: [RemoteProtocol.harnessesCapability]),
                          routes: [.settings(.agents)], tab: .settings),
            // Pi's own (SplitPhonePi), scrolled to its foot: Slash commands, the addendum, Context and tools, Subagents.
            FixtureScreen(name: "settings-pi-engine", hosts: FixtureData.inFleet(FixtureData.configuredHosts()), routes: [.settings(.pi)], tab: .settings,
                          prepare: { _ in await TriggerFlowCheck.scrollDown(holding: nil) }),
            // "subagent" (SplitPhoneSearch): Pi's switches, Agents' Profiles (not on Kestrel yet), a space's profiles.
            FixtureScreen(name: "settings-search-subagent", hosts: FixtureData.configuredHosts(), routes: [.settings(.root)], tab: .settings,
                          prepare: { app in app.navigator.settingsSelection.searchQuery = "subagent" },
                          verify: { _ in
                              let hits = SettingsSearch.hits(for: "subagent", showsHooks: true).map { "\($0.page.title): \($0.rows.joined(separator: ", "))" }
                              let expected = ["Agents: Profiles", "Pi: Native subagents, Show subagent runs", "Spaces: Subagent profiles"]
                              FixtureCheck.report(Set(hits) == Set(expected)
                                  ? "FIXTURE CHECK ok: settings search lists each page's own subagent rows"
                                  : "FIXTURE CHECK FAILED: settings search found \(hits)")
                          }),
            // Pi's Extensions: the pi extensions added in Shepherd or copied from the host's pi, each with its switch.
            FixtureScreen(name: "settings-extensions", hosts: FixtureData.configuredHosts(), routes: [.settings(.pi)], tab: .settings,
                          prepare: { _ in await TriggerFlowCheck.scrollDown(holding: nil) }),
            // Its two dialogs: Add from a Git repository, and Remove…'s confirmation.
            FixtureScreen(name: "settings-extensions-add", hosts: FixtureData.configuredHosts(), routes: [.settings(.pi)], tab: .settings,
                          prepare: { app in
                              await TriggerFlowCheck.scrollDown(holding: nil)
                              SettingsStore.of(app.hosts).addingExtension = true
                          }),
            FixtureScreen(name: "settings-extensions-remove", hosts: FixtureData.configuredHosts(), routes: [.settings(.pi)], tab: .settings,
                          prepare: { app in
                              await TriggerFlowCheck.scrollDown(holding: nil)
                              SettingsStore.of(app.hosts).removingExtension = HostExtension(
                                  id: "your-extensions/added/acme-login", name: "acme-login", subtitle: "", on: true, added: true)
                          }),
            FixtureScreen(name: "settings-mcp-editor", hosts: FixtureData.configuredHosts(), routes: [.settings(.tools)], tab: .settings,
                          prepare: { app in
                              SettingsStore.of(app.hosts).mcpEditor = MCPEditor(hostID: FixtureData.studio, replacing: "postgres", json: FixtureData.postgresJSON)
                          }),
            FixtureScreen(name: "settings-subagents", hosts: FixtureData.configuredHosts(), routes: [.settings(.subagents)], tab: .settings),
            FixtureScreen(name: "settings-subagent-edit", hosts: FixtureData.configuredHosts(),
                          routes: [.settings(.subagents), .settings(.subagent("reviewer.md"))], tab: .settings),
            FixtureScreen(name: "settings-signin-accounts", hosts: FixtureData.configuredHosts(), routes: [.settings(.pi)], tab: .settings),
        ]
    }
}

extension FixtureData {
    /// Puts every scrolling page at its end, once what it reads from the host has stopped making it taller.
    @MainActor static func scrollToEnd() async {
        func scrolls(in view: UIView) -> [UIScrollView] {
            (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap(scrolls)
        }
        var heights: [CGFloat] = []
        for _ in 0..<50 {
            try? await Task.sleep(for: .milliseconds(200))
            let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
            let pages = windows.flatMap(scrolls)
            let now = pages.map(\.contentSize.height)
            for page in pages {
                let end = page.contentSize.height + page.adjustedContentInset.bottom - page.bounds.height
                if end > page.contentOffset.y { page.contentOffset.y = end }
            }
            if now == heights { break }
            heights = now
        }
    }

    static let museSignedOut = [
        HostProviderStatus(id: "meta", name: "Meta", badge: "Subscription", auth: .notSignedIn),
        HostProviderStatus(id: "meta-api", name: "Meta", badge: "API key", auth: .notSignedIn),
    ]
    static let museSignedIn = [
        HostProviderStatus(id: "meta", name: "Meta", badge: "Subscription", auth: .signedIn,
                           detail: "5-hour: 62% left · Resets 3:30 PM\nWeek: 84% left · Resets Fri, 9 AM\nAs of 1:15 PM"),
        HostProviderStatus(id: "meta-api", name: "Meta", badge: "API key", auth: .apiKey),
    ]

    static let codexSignedOut = [
        HostProviderStatus(id: "openai", name: "ChatGPT", badge: "Subscription", auth: .notSignedIn),
        HostProviderStatus(id: "openai-api", name: "OpenAI", badge: "API key", auth: .notSignedIn),
    ]
    static let codexSignedIn = [
        HostProviderStatus(id: "openai", name: "ChatGPT", badge: "Subscription", auth: .signedIn, detail: "ChatGPT Plus"),
        HostProviderStatus(id: "openai-api", name: "OpenAI", badge: "API key", auth: .notSignedIn),
    ]
    /// Antigravity's one row: a version for an agy that runs, or why none can.
    static func antigravity(_ auth: HostProviderStatus.Auth, problem: String? = nil) -> HostProviderStatus {
        var row = HostProviderStatus(id: "google", name: "Google", badge: "Subscription", auth: auth,
                                     detail: problem == nil ? "1.6.2" : nil, problem: problem)
        if auth == .signedIn {
            row.usage = [HostUsageWindow(name: "Gemini models · 5-hour", usedPercent: 38),
                         HostUsageWindow(name: "Gemini models · Week", usedPercent: 16),
                         HostUsageWindow(name: "Claude and GPT models · Week", usedPercent: 71)]
        }
        return row
    }

    /// Studio as a current Shepherd: Goals on, the Design tool off, Subagent defaults set, and
    /// an inventory of servers, profiles and accounts.
    static func configuredHosts(kestrel: [HostProviderStatus] = FixtureData.kestrelSignedOut,
                                muse: [HostProviderStatus]? = nil, claude: Bool? = nil, codex: [HostProviderStatus]? = nil,
                                codexNote: String = "0.154.0", antigravity: HostProviderStatus? = nil,
                                without removed: [String] = []) -> [FixtureHostData] {
        hosts().map { host in
            var host = host
            guard host.id == studio else { return host }
            var settings = hostSettings()
            if muse != nil { settings.harnesses.append(.init(id: "muse", name: "Muse Code", note: "1.2.3", on: true)) }
            if codex != nil {
                // A version alone is a codex threads can run on; anything longer says why they can't.
                let installed = codexNote == "0.154.0"
                settings.harnesses.removeAll { $0.id == "codex" }
                settings.harnesses.append(.init(id: "codex", name: "Codex", note: codexNote, on: installed, installed: installed))
            }
            if let antigravity {
                let ready = antigravity.detail != nil
                settings.harnesses.append(.init(id: "antigravity", name: "Antigravity", note: antigravity.detail ?? "Not installed",
                                                on: ready && antigravity.auth == .signedIn, installed: ready))
            }
            settings.goalsEnabled = true
            if let claude {
                settings.harnesses.append(.init(id: "claude", name: "Claude Code", note: claude ? "2.1.352" : "Not installed",
                                                on: claude, installed: claude))
            }
            if let kestrel = settings.harnesses.firstIndex(where: { $0.id == "kestrel" }) { settings.harnesses[kestrel].on = true }
            settings.subagentDefaults = HostSettings.SubagentDefaults(concurrency: 6, model: "anthropic/claude-sonnet", thinking: .low, context: .fork)
            host.hostSettings = settings
            if !removed.isEmpty { host.capabilities = host.defaultCapabilities.filter { !removed.contains($0) } }
            host.reply = { request in
                guard case .hostInventory(let id, let inventory) = request else { return nil }
                if case .harnessAccounts("antigravity") = inventory {
                    return .hostInventory(id: id, result: .providers(antigravity.map { [$0] } ?? []))
                }
                if case .harnessAccounts("muse") = inventory { return .hostInventory(id: id, result: .providers(muse ?? [])) }
                if case .harnessAccounts("codex") = inventory { return .hostInventory(id: id, result: .providers(codex ?? [])) }
                return .hostInventory(id: id, result: FixtureData.inventory(inventory, kestrel: kestrel))
            }
            return host
        }
    }

    /// Kestrel's own store (`harnessAccounts.v1`), nothing signed in: OpenAI and Google Cloud offered, one key set from the environment.
    static let kestrelSignedOut: [HostProviderStatus] = [
        HostProviderStatus(id: "openai", name: "OpenAI", badge: "Subscription", auth: .notSignedIn,
                           signIn: HostProviderSignIn(id: "openai", name: "OpenAI", oauth: "ChatGPT")),
        HostProviderStatus(id: "gemini", name: "Google Cloud", badge: "Subscription", auth: .notSignedIn,
                           signIn: HostProviderSignIn(id: "gemini", name: "Google Cloud", oauth: "Google")),
        HostProviderStatus(id: "openai-api", name: "OpenAI API", badge: "API key", auth: .notSignedIn,
                           signIn: HostProviderSignIn(id: "openai-api", name: "OpenAI API", apiKey: "key")),
        HostProviderStatus(id: "anthropic", name: "Anthropic", badge: "API key", auth: .apiKey,
                           signIn: HostProviderSignIn(id: "anthropic", name: "Anthropic", apiKey: "key")),
        HostProviderStatus(id: "kimi", name: "Kimi", badge: "API key", auth: .notSignedIn,
                           signIn: HostProviderSignIn(id: "kimi", name: "Kimi", apiKey: "key")),
        HostProviderStatus(id: "deepseek", name: "DeepSeek", badge: "API key", auth: .environment, detail: "DEEPSEEK_API_KEY",
                           signIn: HostProviderSignIn(id: "deepseek", name: "DeepSeek", apiKey: "key")),
    ]

    /// The same with OpenAI signed in through ChatGPT.
    static let kestrelSignedIn: [HostProviderStatus] = kestrelSignedOut.map { row in
        guard row.id == "openai", row.badge == "Subscription" else { return row }
        var row = row
        row.auth = .signedIn
        row.detail = "ChatGPT Plus · sam.rivera@example.com"
        return row
    }

    static func inventory(_ request: RemoteHostInventoryRequest, kestrel: [HostProviderStatus] = kestrelSignedOut) -> RemoteHostInventoryResult {
        switch request {
        case .harnessAccounts("claude"):
            let now = Date().timeIntervalSince1970
            var subscription = HostProviderStatus(id: "subscription", name: "Claude", badge: "Subscription", auth: .signedIn,
                usage: [.init(name: "5-hour", usedPercent: 42, resetsAt: now + 3600),
                        .init(name: "Week", usedPercent: 18, resetsAt: now + 302400)])
            subscription.usageObservedAt = now - 60
            return .providers([subscription, .init(id: "api-key", name: "Anthropic", badge: "API key", auth: .notSignedIn)])
        case .harnessAccounts:
            return .providers(kestrel)
        case .mcp:
            return .mcp(HostMCPInventory(servers: [
                HostMCPServer(name: "linear", kind: .remote, endpoint: "https://mcp.linear.app/mcp", status: .connected, signIn: "Signed in",
                              tools: 23, exposure: .proxy, oauth: true, signedIn: true),
                HostMCPServer(name: "sentry", kind: .remote, endpoint: "https://mcp.sentry.dev/mcp", status: .needsYou, signIn: "Not signed in",
                              exposure: .proxy, oauth: true, signedIn: false),
                HostMCPServer(name: "postgres", kind: .local, endpoint: "uvx postgres-mcp --access-mode=restricted", status: .error,
                              note: "connection refused", signIn: "DATABASE_URI in Keychain", enabled: false, exposure: .direct),
            ], configPath: "~/Library/Application Support/Shepherd/mcp.json", checkedAt: start / 1000 - 300))
        case .subagents:
            return .subagents([
                HostSubagentProfile(file: "reviewer.md", name: "reviewer", description: "Reviews a diff for correctness.", tools: ["read", "grep"],
                                    isDefault: true, fingerprint: "ab12"),
                HostSubagentProfile(file: "team/scout.md", name: "scout", description: "Finds the code a task touches.", context: "fork"),
            ])
        case .subagent(let file):
            return .subagent(HostSubagentProfileText(file: file, text: reviewerProfile, fingerprint: "ab12"))
        case .providers:
            return .providers([
                HostProviderStatus(id: "anthropic", name: "Anthropic", badge: "Subscription", auth: .signedIn, detail: "Claude Pro or Max",
                                   accounts: 2, activeAccount: "work",
                                   accountList: [HostProviderAccount(id: "a1", name: "work", active: true),
                                                 HostProviderAccount(id: "a2", name: "personal", active: false)],
                                   rotate: true),
                HostProviderStatus(id: "openai-codex", name: "OpenAI Codex", badge: "Subscription", auth: .notSignedIn, detail: "ChatGPT Plus or Pro"),
                HostProviderStatus(id: "deepseek", name: "DeepSeek", badge: "API key", auth: .apiKey, detail: "$DEEPSEEK_API_KEY",
                                   balance: HostBalance(amount: 110, currency: "CNY")),
                HostProviderStatus(id: "acme", name: "Acme", badge: "Subscription", auth: .signedIn, detail: "Acme account · from acme-login",
                                   usage: [HostUsageWindow(name: "Month", usedPercent: 42)],
                                   balance: HostBalance(amount: 18.4, currency: "USD", label: "Credit")),
            ])
        case .extensions:
            return .extensions([
                HostExtension(id: "your-extensions/added/acme-login", name: "acme-login",
                              subtitle: "Adds Acme sign-in, /acme-usage · Added from https://github.com/acme/pi-login", on: true, added: true,
                              support: .works, supportDetail: "Everything it registered works in Shepherd."),
                HostExtension(id: "your-extensions/added/acme-footer", name: "acme-footer",
                              subtitle: "Adds 1 event hook · Not shown in Shepherd: footer or header · Added from ~/code/acme-footer", on: true, added: true,
                              support: .partly, supportDetail: "Its code uses terminal UI Shepherd may not show: footer or header."),
                HostExtension(id: "your-extensions/added/acme-tools", name: "acme-tools", subtitle: "Added from ~/code/acme-tools", on: true,
                              failure: "Cannot find module 'acme-sdk'", added: true),
                HostExtension(id: "your-extensions/review.ts", name: "review", subtitle: "From your pi · extensions/review.ts", on: false),
            ])
        }
    }

    static let reviewerProfile = """
        ---
        name: reviewer
        description: Reviews a diff for correctness.
        tools: [read, grep, find, ls]
        ---
        Review the assigned patch for correctness, then for clarity. Report findings with file and line.

        """

    static let postgresJSON = """
        {
          "mcpServers": {
            "postgres": {
              "command": "uvx",
              "args": ["postgres-mcp", "--access-mode=restricted"],
              "env": { "DATABASE_URI": "${keychain:postgres/DATABASE_URI}", "PGAPPNAME": "••••••••" }
            }
          }
        }
        """
}
