import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

// Home track's settings and hosts screens.
extension FixtureCatalog {
    private static let suggestionsDamageMessage = "Couldn't read suggested instructions at /tmp/acme/instructions/suggestions.json on the host. Fix access, restore a backup, or move or delete the file to start fresh. Then refresh Experiments."

    private static func damagedSuggestionsHosts() -> [FixtureHostData] {
        let message = suggestionsDamageMessage
        return FixtureData.hosts().prefix(1).map { data in
            var host = data
            host.reply = { request in
                guard case .suggestions(let id, _) = request else { return nil }
                return .error(id: id, code: "suggestions_unavailable", message: message)
            }
            return host
        }
    }

    static var settings: [FixtureScreen] {
        [
            FixtureScreen(name: "settings", routes: [.settings(.root)], tab: .settings),
            FixtureScreen(name: "appearance", routes: [.settings(.appearance)], tab: .settings),
            FixtureScreen(name: "notifications", routes: [.settings(.notifications)], tab: .settings),
            // Threads muted from their long-press menus, found again here with Unmute.
            FixtureScreen(name: "notifications-muted", hosts: FixtureData.mutedThreads(), routes: [.settings(.notifications)], tab: .settings),
            FixtureScreen(name: "diagnostics", routes: [.settings(.diagnostics)], tab: .settings),
            // Add a Mac: the Macs Bonjour found, the code half entered, and the ways it can go wrong.
            FixtureScreen(name: "addhost", routes: [.settings(.fleet), .settings(.host(nil))], tab: .settings,
                          setup: { FixtureData.pairing(code: "4829") }),
            FixtureScreen(name: "addhost-sheet", presented: .settings(.host(nil)), setup: { FixtureData.pairing(code: "4829") }),
            FixtureScreen(name: "addhost-refused", routes: [.settings(.fleet), .settings(.host(nil))], tab: .settings,
                          setup: { FixtureData.pairing(code: "482913", failure: "That code isn't right. 4 tries left.") }),
            FixtureScreen(name: "addhost-none", routes: [.settings(.fleet), .settings(.host(nil))], tab: .settings,
                          setup: { FixtureData.pairing(found: [], code: "") }),
            // Each host's own settings (hostSettings.v1), on Macs of one fleet: the page says which Mac it changes.
            FixtureScreen(name: "settings-models", hosts: FixtureData.inFleet(), routes: [.settings(.models)], tab: .settings),
            // A settings model field's picker (`HarnessModelField`): the default model's, as a tap on its row opens it.
            FixtureScreen(name: "settings-models-picker", hosts: FixtureData.inFleet(), routes: [.settings(.models)], tab: .settings,
                          prepare: { _ in
                              SidebarAutomationsCheck.enableAccessibility()
                              await FixturePress.press(anyOf: ["Default model"], "Open the default model's picker") {
                                  MobileHarnessPicker.active?.loading == false
                              }
                              await ModelPickerCheck.run()
                          }),
            FixtureScreen(name: "settings-agents", hosts: FixtureData.inFleet(), routes: [.settings(.agents)], tab: .settings),
            FixtureScreen(name: "settings-worktrees", hosts: FixtureData.inFleet(), routes: [.settings(.worktrees)], tab: .settings),
            // Its lower half: When work is done and Deleting a worktree agent.
            FixtureScreen(name: "settings-worktrees-lower", hosts: FixtureData.inFleet(), routes: [.settings(.worktrees)], tab: .settings,
                          prepare: { _ in await TriggerFlowCheck.scrollDown(holding: nil) }),
            // Its Worktree storage page, the view the Mac draws too (`WorktreeStorageList`).
            FixtureScreen(name: "settings-worktree-storage", hosts: FixtureData.inFleet(),
                          routes: [.settings(.worktrees), .settings(.worktreeStorage)], tab: .settings),
            FixtureScreen(name: "settings-tools", routes: [.settings(.tools)], tab: .settings),
            // Root instructions, the fleet's (instructions.v1): one copy, no host to pick.
            FixtureScreen(name: "settings-instructions", routes: [.settings(.instructions)], tab: .settings),
            FixtureScreen(name: "settings-instructions-edit", routes: [.settings(.instructions), .settings(.instructionsFile(.agents))],
                          tab: .settings, prepare: { app in await FixtureData.draft(app, .agents, adding: "- Always run `sqlc vet` after a query change.") }),
            FixtureScreen(name: "settings-pi-edit", routes: [.settings(.pi), .settings(.instructionsFile(.appendSystem))],
                          tab: .settings, prepare: { app in
                              await FixtureData.draft(app, .appendSystem, adding: "- Keep examples concise.")
                          }, verify: { app in
                              let store = SettingsStore.of(app.hosts)
                              let model = store.instructions
                              let pages = SettingsSearch.hits(for: "APPEND_SYSTEM.md", showsHooks: true).map(\.page)
                              let legacy = SettingsSearch.hits(for: "System prompt", showsHooks: true, showsHarnesses: false, showsPi: true).map(\.page)
                              let saves = model.history(.appendSystem, in: store.hosts)
                              let scoped = pages == [.pi] && legacy == [.pi] && store.instructionsValue == "AGENTS.md"
                                  && model.isEdited(.appendSystem) && !model.isEdited(.agents)
                                  && saves.count == 2 && saves.allSatisfy { $0.file == .appendSystem }
                              FixtureCheck.report(scoped ? "FIXTURE CHECK ok: Pi owns the addendum, draft and history"
                                  : "FIXTURE CHECK FAILED: Pi instruction scope, search, draft or history")
                          }),
            // No Mac to read them from: "Add a Mac in Settings ▸ Fleet to start."
            FixtureScreen(name: "settings-instructions-empty", hosts: [], routes: [.settings(.instructions)], tab: .settings),
            // Agent skills on every host (skills.v1): the list, pdf's detail with its update,
            // and a repository's skills to pick from.
            FixtureScreen(name: "settings-skills", routes: [.settings(.skills)], tab: .settings),
            FixtureScreen(name: "settings-skill", routes: [.settings(.skills), .settings(.skill("pdf"))], tab: .settings),
            // acme/skills' pdf on skills.sh, while pdf from anthropics/skills is installed: Name taken, no Install.
            FixtureScreen(name: "settings-skill-result-name-taken",
                          routes: [.settings(.skills), .settings(.skillResult(DirectorySkill(slug: "pdf", name: "pdf", source: "acme/skills",
                                                                                             installs: 1_200)))],
                          tab: .settings),
            FixtureScreen(name: "settings-skills-repo", hosts: FixtureData.skillsRepoHosts(),
                          routes: [.settings(.skills), .settings(.skillsRepo("anthropics/skills"))], tab: .settings),
            // A host whose skills.json won't read: the banner, with every skill shown without a source.
            FixtureScreen(name: "settings-skills-damaged", hosts: FixtureData.skillsDamagedHosts(), routes: [.settings(.skills)], tab: .settings),
            FixtureScreen(name: "settings-skill-damaged", hosts: FixtureData.skillsDamagedHosts(),
                          routes: [.settings(.skills), .settings(.skill("pdf"))], tab: .settings),
            // Suggested instructions on every host (suggestions.v1).
            FixtureScreen(name: "settings-experiments", hosts: FixtureData.suggestingHosts(), routes: [.settings(.experiments)], tab: .settings),
            FixtureScreen(name: "settings-experiments-off", routes: [.settings(.experiments)], tab: .settings),
            FixtureScreen(name: "settings-suggestions-damaged", hosts: damagedSuggestionsHosts(),
                          routes: [.settings(.experiments)], tab: .settings,
                          prepare: { app in
                              let store = SettingsStore.of(app.hosts)
                              Task { await store.suggestions.refresh(store.hosts) }
                              await FixtureCheck.wait("the host's suggestions warning", seconds: 12) {
                                  store.suggestions.unavailable.values.contains(suggestionsDamageMessage)
                              }
                              FixtureCheck.report("FIXTURE CHECK ok: Experiments received the host's suggestions warning")
                          }),
            FixtureScreen(name: "settings-suggestion", hosts: FixtureData.suggestingHosts(),
                          routes: [.settings(.experiments), .settings(.suggestion(FixtureData.joinKeys))], tab: .settings),
            // Settings search (S5): "model" matches the Models page and its model rows.
            // Duo uses the compact list; iPad shows the results beside Models, with one row selected.
            FixtureScreen(name: "settings-search", routes: [.settings(.root)], tab: .settings,
                          prepare: { app in
                              await HomeFeed.of(app.hosts).refresh()
                              let selection = app.navigator.settingsSelection
                              selection.searchQuery = "model"
                              selection.select(.models, row: "Model")
                          },
                          verify: { app in
                              let aliases: [(String, SettingsPage, String)] = [
                                  ("Claude Code", .hooks, ".claude/settings.json"), ("config.toml", .hooks, ".codex/hooks.json"),
                                  ("Pi settings", .spaces, "Harness settings"), ("compaction", .spaces, "Context and tools"),
                                  ("Fetch before creating", .git, "Fetch first"), ("Waiting for you", .experiments, "Waiting"),
                                  ("Child threads", .agents, "Threads can start threads"), ("queue", .agents, "Send queued messages"),
                              ]
                              let matched = aliases.allSatisfy { query, page, row in
                                  SettingsSearch.hits(for: query, showsHooks: true).contains { $0.page == page && $0.rows.contains(row) }
                              }
                              FixtureCheck.report(matched ? "FIXTURE CHECK ok: settings aliases show current labels"
                                  : "FIXTURE CHECK FAILED: settings aliases did not match current labels")
                              let hits = SettingsSearch.hits(for: "model", showsHooks: true)
                              let selection = app.navigator.settingsSelection
                              let selected = hits.flatMap { page, rows in rows.filter { selection.isSelected(page, row: $0) } }
                              FixtureCheck.report(selected == ["Model"]
                                  ? "FIXTURE CHECK ok: settings search selects one matching Models row"
                                  : "FIXTURE CHECK FAILED: settings search selected \(selected)")
                          }),
            // The iPad's list beside a page (iPadSettingsInstructions).
            FixtureScreen(name: "settings-pad-instructions", routes: [.settings(.root)], tab: .settings, prepare: { app in
                app.navigator.settingsSelection.page = .instructions
                await FixtureData.draft(app, .agents, adding: "- Prefer a draft PR over a long explanation.")
            }),
            FixtureScreen(name: "settings-pad-experiments", hosts: FixtureData.suggestingHosts(), routes: [.settings(.root)], tab: .settings,
                          prepare: { app in app.navigator.settingsSelection.page = .experiments }),
            FixtureScreen(name: "settings-pad-skills", routes: [.settings(.root)], tab: .settings,
                          prepare: { app in app.navigator.settingsSelection.page = .skills }),
            FixtureScreen(name: "settings-pad-skills-damaged", hosts: FixtureData.skillsDamagedHosts(), routes: [.settings(.root)], tab: .settings,
                          prepare: { app in app.navigator.settingsSelection.page = .skills }),
        ]
    }
}

extension FixtureData {
    /// Add a Mac's seams: the Macs Bonjour found, and a code (and refusal) already on the screen.
    @MainActor static func pairing(found: [FoundMac] = [
        FoundMac(id: "mini", name: "Mac mini", version: "1.9", idHash: "aaaaaaaaaaaaaaaa", address: "192.168.1.52", port: 7434),
        FoundMac(id: "studio", name: "Mac Studio", version: "1.9", idHash: "bbbbbbbbbbbbbbbb", address: "192.168.1.60", port: 7434),
    ], code: String, failure: String? = nil) {
        MobilePairing.source = { update in update(found); return {} }
        MobilePairing.seed = { model in
            model.picked = found.first?.id
            model.code = code
            if let failure { model.phase = .failed(failure) }
        }
    }

    /// Two of the studio's threads muted on the host (`Agent.pushMuted`).
    static func mutedThreads() -> [FixtureHostData] {
        hosts().map { host in
            var host = host
            if host.id == studio { for index in host.state.agents.indices.prefix(2) { host.state.agents[index].pushMuted = true } }
            return host
        }
    }

    /// The given hosts (the usual ones by default), with the laptop up but refusing the phone's token.
    static func refusingLaptop(_ hosts: [FixtureHostData] = hosts()) -> [FixtureHostData] {
        hosts.map { host in
            var host = host
            if host.id == laptop {
                host.online = true
                host.refusesToken = true
            }
            return host
        }
    }

    /// What a scan of a host's linked worktrees answers: one with build output to clear, one to remove, one in use.
    static let worktreeStorage: [WorktreeStorageRow] = [
        WorktreeStorageRow(repository: "acme-web", path: "/Users/robin/worktrees/acme-web/login-form", branch: "feat/login-form", ownership: "Shepherd",
                           status: "Clean", bytes: 2_400_000_000,
                           actions: [.init(id: UUID(uuidString: "00000000-0000-0000-0000-0000000005A1")!, output: "node_modules", bytes: 1_900_000_000)]),
        WorktreeStorageRow(repository: "acme-web", path: "/Users/robin/worktrees/acme-web/old-nav", branch: "fix/old-nav", ownership: "Shepherd",
                           status: "Merged", bytes: 310_000_000,
                           actions: [.init(id: UUID(uuidString: "00000000-0000-0000-0000-0000000005A2")!, output: nil, bytes: 310_000_000)]),
        WorktreeStorageRow(repository: "payments-api", path: "/Users/robin/src/payments-retry", branch: "feat/retry", ownership: "External",
                           status: "In use", bytes: nil, actions: []),
    ]

    /// The given hosts (the usual ones by default) as Macs of one fleet, so what a fleet keeps the same changes every Mac.
    static func inFleet(_ hosts: [FixtureHostData] = hosts()) -> [FixtureHostData] {
        hosts.map { host in
            var host = host
            if host.online { host.fleet = FleetFixtureData.snapshot() }
            return host
        }
    }

    /// A host's settings, as a Mac with Shepherd's defaults answers them.
    static func hostSettings(pi: String = "0.87.1") -> HostSettings {
        HostSettings(
            shepherdVersion: "0.4.2", piVersion: pi, defaultModel: "anthropic/claude-opus", defaultThinking: .medium,
            queueDelivery: .all, mergePRAutomatically: true, mergeMethod: .squash, closeOnMerge: true, backgroundService: true,
            harnesses: [HostSettings.Harness(id: "pi", name: "Pi", note: "Built in", on: true),
                        HostSettings.Harness(id: "kestrel", name: "Kestrel", note: "0.1.20", on: false)],
            bundledExtensions: [
                HostSettings.BundledExtension(id: "panes", name: "Panes and agent tools", on: true),
                HostSettings.BundledExtension(id: "review", name: "Diff review tool", on: true),
                HostSettings.BundledExtension(id: "nativeSubagents", name: "Native subagents", on: false),
                HostSettings.BundledExtension(id: "subagents", name: "Subagent display", on: true),
                HostSettings.BundledExtension(id: "mcp", name: "MCP servers", on: true),
                HostSettings.BundledExtension(id: "browser", name: "Browser tools", on: true),
                HostSettings.BundledExtension(id: "usage", name: "Subscription usage", on: true),
                HostSettings.BundledExtension(id: "context", name: "Trim old tool output from the model's context", on: true),
                HostSettings.BundledExtension(id: "deferTools", name: "Defer rarely used tools", on: true),
                HostSettings.BundledExtension(id: "codemode", name: "Codemode", on: true),
            ],
            installedExtensions: ["npm:@example/pi-tools@1.0.0", "~/pi/checks.ts"],
            updatePiDaily: true
        )
    }

    /// The root instructions every fixture host keeps (MobileInstructionsEdit,
    /// iPadSettingsInstructions).
    static func instructions(agents: String = agentsFile) -> InstructionsSnapshot {
        InstructionsSnapshot(
            agents: agents, appendSystem: appendSystemFile, directory: "~/Library/Application Support/Shepherd/instructions",
            history: [
                InstructionHistoryEntry(id: UUID(uuidString: "1A5E0000-0000-4000-8000-000000000001")!, file: .agents,
                                        savedAt: start / 1000 - 7_200, summary: "Added “Migrations are reversible.”", origin: "iPhone"),
                InstructionHistoryEntry(id: UUID(uuidString: "1A5E0000-0000-4000-8000-000000000002")!, file: .agents,
                                        savedAt: start / 1000 - 180_000, summary: "Synced from Studio", origin: "Studio"),
                InstructionHistoryEntry(id: UUID(uuidString: "1A5E0000-0000-4000-8000-000000000003")!, file: .appendSystem,
                                        savedAt: start / 1000 - 3_600, summary: "Added “Keep replies short.”", origin: "Studio"),
                InstructionHistoryEntry(id: UUID(uuidString: "1A5E0000-0000-4000-8000-000000000004")!, file: .appendSystem,
                                        savedAt: start / 1000 - 86_400, summary: "Added migration guidance", origin: "iPad"),
            ]
        )
    }

    static let agentsFile = """
        # How I work

        ## Stack
        - Go 1.23 services that talk gRPC. Protos live in `contracts` and go through buf.
        - Kafka for events, always through the transactional outbox.
        - Postgres with sqlc. No hand-written SQL in Go files.
        - Web UIs are Go templates and HTMX. No SPA frameworks.

        ## Before you say you're done
        - `go test ./...` and `buf lint` pass.
        - Migrations are reversible.
        - Small commits, imperative subjects, no emoji.

        """

    static let appendSystemFile = """
        Never push to main or force-push. Open a PR instead.
        Never print or commit anything from .env files.
        Ask before running a migration against anything but a local or throwaway database.
        Keep replies short. Lead with what changed.

        """

    /// The suggestion the detail screen opens.
    static let joinKeys = UUID(uuidString: "5A660000-0000-4000-8000-000000000001")!

    /// The usual hosts with Suggested instructions on and lines waiting on two of them
    /// (MobileExperiments).
    static func suggestingHosts() -> [FixtureHostData] {
        let now = start / 1000
        let on = SuggestedInstructionsSettings(enabled: true, since: now - 1_000_000)
        return hosts().map { host in
            var host = host
            switch host.id {
            case studio:
                host.suggestions = SuggestionsSnapshot(settings: on, waiting: [
                    InstructionSuggestion(id: joinKeys, line: "- Ask for join keys before adding an event.",
                                          reason: "The funnel query double-counted until the event carried the session and order ids.",
                                          file: .agents, source: SuggestionSource(kind: .thread, name: "Checkout funnel events"),
                                          suggestedAt: now - 600),
                    InstructionSuggestion(line: "- Don't skip or retry a flaky test; find the race.",
                                          reason: "The ledger test failed twice before the shared clock turned up.",
                                          file: .appendSystem, source: SuggestionSource(kind: .thread, name: "Fix flaky ledger test"),
                                          suggestedAt: now - 86_400),
                ])
            case buildBox:
                host.suggestions = SuggestionsSnapshot(settings: on, waiting: [
                    InstructionSuggestion(line: "- Run `go mod tidy` and commit go.sum with any dependency bump.",
                                          reason: "CI failed on a stale go.sum.",
                                          file: .agents, source: SuggestionSource(kind: .automation, name: "Nightly dependency bump"),
                                          suggestedAt: now - 3_600),
                ])
            default:
                break
            }
            return host
        }
    }

    /// Reads every host's instructions, then leaves a draft of `file` with a line added, as the
    /// editor shows one being typed.
    @MainActor static func draft(_ app: MobileApp, _ file: InstructionFile, adding line: String) async {
        let store = SettingsStore.of(app.hosts)
        await store.refresh()
        // The page may already be refreshing. setText ignores drafts until a host has answered.
        await FixtureCheck.wait("the saved \(file.fileName) before editing", seconds: 12) {
            store.instructions.saved(file, in: store.hosts) != nil && !store.instructions.busy
        }
        let text = store.instructions.text(file, in: store.hosts)
        store.instructions.setText(text + line + "\n", file: file, in: store.hosts)
    }
}
