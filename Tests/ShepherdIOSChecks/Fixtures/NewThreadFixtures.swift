import Foundation
import UIKit
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSpeech
import ShepherdUI

// New thread track's screens: the form, Where it runs (the iPad's Run on popover), the model
// picker, Add repo's folder browser, a host on an older Shepherd, images, an error, and every
// host offline. Hosts answer creationOptions and listDir here; creating anything is refused.
extension FixtureCatalog {
    static var newThread: [FixtureScreen] {
        [
            FixtureScreen(name: "newthread", hosts: NewThreadFixtures.hosts(),
                          routes: NewThreadFixtures.behind, presented: NewThreadFixtures.compose,
                          prepare: { _ in await NewThreadFixtures.form() }),
            // The host's default model takes no thinking level: no Thinking chip.
            FixtureScreen(name: "newthread-plain-model", hosts: ThreadFixtures.plainModel(NewThreadFixtures.hosts()),
                          routes: NewThreadFixtures.behind, presented: NewThreadFixtures.compose,
                          prepare: { _ in
                              await NewThreadFixtures.form()
                              await FixtureWindows.wait("new thread model catalog", seconds: 5) { NewThreadModel.active?.models != nil }
                          }),
            FixtureScreen(name: "newthread-where", hosts: NewThreadFixtures.hosts(),
                          routes: NewThreadFixtures.behind, presented: NewThreadFixtures.compose,
                          prepare: { app in
                              await NewThreadFixtures.form { $0.panel = app.navigator.layout == .pad ? .host : .workspace }
                              if app.navigator.layout == .pad { await NewThreadPopoverCheck.run("Run on") }
                          }),
            FixtureScreen(name: "newthread-repo", hosts: NewThreadFixtures.hosts(),
                          routes: NewThreadFixtures.behind, presented: NewThreadFixtures.compose,
                          prepare: { app in
                              await NewThreadFixtures.form { $0.panel = app.navigator.layout == .pad ? .repo : .workspace }
                              if app.navigator.layout == .pad { await NewThreadPopoverCheck.run("Repo") }
                          }),
            FixtureScreen(name: "newthread-worktree", hosts: NewThreadFixtures.hosts(),
                          routes: NewThreadFixtures.behind, presented: NewThreadFixtures.compose,
                          prepare: { app in
                              await NewThreadFixtures.form { form in
                                  form.workspaceAnchor = .worktree
                                  form.panel = app.navigator.layout == .pad ? .worktree : .workspace
                              }
                              if app.navigator.layout == .pad { await NewThreadPopoverCheck.run("New worktree") }
                          }),
            // Where it runs' Base row pushed: the repo's branches, as the Mac's base picker lists them.
            FixtureScreen(name: "newthread-branches", hosts: NewThreadFixtures.hosts(),
                          routes: NewThreadFixtures.behind, presented: NewThreadFixtures.compose,
                          prepare: { app in
                              await NewThreadFixtures.form { form in
                                  form.panel = app.navigator.layout == .pad ? .worktree : .workspace
                              }
                              try? await Task.sleep(for: .seconds(1))
                              NewThreadModel.active?.workspacePath = [.branches]
                              await FixtureWindows.wait("new thread branches", seconds: 5) { NewThreadModel.active?.branches != nil }
                              if app.navigator.layout == .pad { await NewThreadPopoverCheck.run("Base") }
                          }),
            // Where it runs' Repo row pushed: every repo, searchable.
            FixtureScreen(name: "newthread-repos", hosts: NewThreadFixtures.hosts(),
                          routes: NewThreadFixtures.behind, presented: NewThreadFixtures.compose,
                          prepare: { app in
                              await NewThreadFixtures.form { $0.panel = app.navigator.layout == .pad ? .repo : .workspace }
                              if app.navigator.layout != .pad {
                                  try? await Task.sleep(for: .seconds(1))
                                  NewThreadModel.active?.workspacePath = [.repo]
                              }
                              if app.navigator.layout == .pad { await NewThreadPopoverCheck.run("Repo") }
                          }),
            FixtureScreen(name: "newthread-models", hosts: NewThreadFixtures.hosts(),
                          routes: NewThreadFixtures.behind, presented: NewThreadFixtures.compose,
                          prepare: { app in
                              await NewThreadFixtures.form { $0.panel = .model }
                              if app.navigator.layout == .pad { await NewThreadPopoverCheck.run("Model") }
                              await ModelPickerCheck.run()
                          }),
            // The picker where the host has Kestrel on (PickerPhone, PickerIPad): it opens on Kestrel, the chosen model's harness.
            FixtureScreen(name: "newthread-models-harnesses", hosts: NewThreadFixtures.harnessHosts(),
                          routes: NewThreadFixtures.behind, presented: NewThreadFixtures.compose,
                          prepare: { app in
                              await NewThreadFixtures.form { form in
                                  form.setModel("kestrel:openai-codex/gpt-6")
                                  form.panel = .model
                              }
                              if app.navigator.layout == .pad { await NewThreadPopoverCheck.run("Model") }
                              await ModelPickerCheck.run()
                          }),
            // Codex on beside pi: the picker opens on it, its models led by its id.
            FixtureScreen(name: "newthread-models-codex", hosts: NewThreadFixtures.codexHosts(),
                          routes: NewThreadFixtures.behind, presented: NewThreadFixtures.compose,
                          prepare: { app in
                              await NewThreadFixtures.form { form in
                                  form.setModel("codex:openai/gpt-6")
                                  form.panel = .model
                              }
                              if app.navigator.layout == .pad { await NewThreadPopoverCheck.run("Model") }
                              await ModelPickerCheck.run()
                          }),
            // The picker presented while the prompt's keyboard is still coming up, which used to leave its list a sliver.
            FixtureScreen(name: "newthread-models-keyboard", hosts: NewThreadFixtures.hosts(),
                          routes: NewThreadFixtures.behind, presented: NewThreadFixtures.compose,
                          prepare: { _ in
                              await NewThreadFixtures.form()
                              await FixtureWindows.wait("the keyboard that opens the picker", seconds: 10) { NewThreadModel.active?.panel == .model }
                              await ModelPickerCheck.run()
                          },
                          setup: { NewThreadFixtures.openModelsOnKeyboard() }),
            FixtureScreen(name: "newthread-picker-changes", hosts: NewThreadFixtures.harnessHosts(),
                          routes: NewThreadFixtures.behind, presented: NewThreadFixtures.compose,
                          prepare: { _ in
                              SidebarAutomationsCheck.enableAccessibility()
                              await NewThreadFixtures.form { form in
                                  form.setModel("kestrel:openai-codex/gpt-6")
                                  form.panel = .model
                              }
                              await ModelPickerCheck.run()
                              await NewThreadFixtures.exercisePicker()
                          }),
            FixtureScreen(name: "newthread-models-recent", hosts: {
                var hosts = NewThreadFixtures.harnessHosts()
                hosts[0].enabledHarnesses = ["pi", "claude", "kestrel"]
                return hosts
            }(), routes: NewThreadFixtures.behind, presented: NewThreadFixtures.compose,
                          prepare: { _ in
                              await NewThreadFixtures.form { form in
                                  LastNewThreadModel.record("anthropic/claude-opus-5", host: form.hostID)
                                  LastNewThreadModel.record("kestrel:anthropic/claude-opus-5", host: form.hostID)
                                  form.setModel("anthropic/claude-opus-5")
                                  form.panel = .model
                              }
                          }),
            FixtureScreen(name: "newthread-muse-rejected", hosts: {
                var hosts = NewThreadFixtures.harnessHosts()
                hosts[0].enabledHarnesses = ["pi", "kestrel", "muse"]
                hosts[0].museEmptyReason = .rejected
                return hosts
            }(), routes: NewThreadFixtures.behind, presented: NewThreadFixtures.compose,
                          prepare: { app in
                              await NewThreadFixtures.form { form in
                                  form.setModel("anthropic/claude-opus-5")
                                  form.panel = .model
                              }
                              await FixtureWindows.wait("Muse in the host’s model picker", seconds: 10) {
                                  MobileHarnessPicker.active?.rail.contains { $0.id == "harness:muse" } == true
                              }
                              if app.navigator.layout == .pad { await NewThreadPopoverCheck.run("Model") }
                              MobileHarnessPicker.active?.choose(tab: "harness:muse")
                              FixtureCheck.check(MobileHarnessPicker.active?.empty?.title == "Meta rejected the credential",
                                                 "the picker distinguishes rejection from sign-out")
                          }),
            // Antigravity on and signed in, its list not read: "Couldn't load models" and Try again.
            FixtureScreen(name: "newthread-models-failed", hosts: {
                var hosts = NewThreadFixtures.harnessHosts()
                hosts[0].enabledHarnesses = ["pi", "kestrel", "antigravity"]
                hosts[0].failedHarnesses = ["antigravity"]
                return hosts
            }(), routes: NewThreadFixtures.behind, presented: NewThreadFixtures.compose,
                          prepare: { app in
                              await NewThreadFixtures.form { form in
                                  form.setModel("anthropic/claude-opus-5")
                                  form.panel = .model
                              }
                              try? await Task.sleep(for: .seconds(1))
                              MobileHarnessPicker.active?.choose(tab: "harness:antigravity")
                              if app.navigator.layout == .pad { await NewThreadPopoverCheck.run("Model") }
                          }),
            // No harness is on: "Choose model", why Send is off, and one way forward (HarnessReadyTouch).
            FixtureScreen(name: "newthread-ready-none", hosts: NewThreadFixtures.noHarnessHosts(),
                          routes: NewThreadFixtures.behind, presented: NewThreadFixtures.compose,
                          prepare: { _ in await NewThreadFixtures.readiness("no harness", keeps: false) }),
            // The saved model's harness is signed out there: the chip keeps it with a warning, and the card has the way to keep it.
            FixtureScreen(name: "newthread-ready-signin", hosts: NewThreadFixtures.signedOutHosts(),
                          routes: NewThreadFixtures.behind, presented: NewThreadFixtures.compose,
                          prepare: { _ in await NewThreadFixtures.readiness("the signed-out harness", keeps: true) }),
            FixtureScreen(name: "newthread-ready-signin-models", hosts: NewThreadFixtures.signedOutHosts(),
                          routes: NewThreadFixtures.behind, presented: NewThreadFixtures.compose,
                          prepare: { app in
                              await NewThreadFixtures.readiness("the signed-out harness", keeps: true)
                              NewThreadModel.active?.panel = .model
                              if app.navigator.layout == .pad { await NewThreadPopoverCheck.run("Model") }
                          }),
            // A search across both harnesses: "opus" in pi's and Kestrel's.
            FixtureScreen(name: "newthread-models-search", hosts: NewThreadFixtures.harnessHosts(),
                          routes: NewThreadFixtures.behind, presented: NewThreadFixtures.compose,
                          prepare: { app in
                              await NewThreadFixtures.form { form in
                                  form.setModel("kestrel:openai-codex/gpt-6")
                                  form.panel = .model
                              }
                              try? await Task.sleep(for: .seconds(1))
                              MobileHarnessPicker.active?.query = "opus"
                              if app.navigator.layout == .pad { await NewThreadPopoverCheck.run("Model") }
                          }),
            FixtureScreen(name: "newthread-folders", hosts: NewThreadFixtures.hosts(),
                          routes: NewThreadFixtures.behind, presented: NewThreadFixtures.compose,
                          prepare: { app in
                              await NewThreadFixtures.form { form in
                                  form.panel = app.navigator.layout == .pad ? .repo : .workspace
                              }
                              try? await Task.sleep(for: .seconds(1))
                              NewThreadModel.active?.browseFolders()
                              if app.navigator.layout == .pad { await NewThreadPopoverCheck.run("Folders") }
                          }),
            FixtureScreen(name: "newthread-oldhost", hosts: NewThreadFixtures.hosts(oldBuildHost: true),
                          routes: NewThreadFixtures.behind, presented: .newThread(.compose(host: FixtureData.buildBox)),
                          prepare: { app in
                              await NewThreadFixtures.form { $0.panel = app.navigator.layout == .pad ? .host : .workspace }
                              if app.navigator.layout == .pad { await NewThreadPopoverCheck.run("Run on") }
                          }),
            FixtureScreen(name: "newthread-images", hosts: NewThreadFixtures.hosts(),
                          routes: NewThreadFixtures.behind, presented: NewThreadFixtures.compose,
                          prepare: { _ in
                              await NewThreadFixtures.form { form in
                                  for (index, color) in [UIColor.systemTeal, .systemOrange].enumerated() {
                                      if let image = NewThreadFixtures.image(color, name: "screenshot-\(index + 1)") { form.add(image) }
                                  }
                              }
                          }),
            FixtureScreen(name: "newthread-error", hosts: NewThreadFixtures.hosts(),
                          routes: NewThreadFixtures.behind, presented: NewThreadFixtures.compose,
                          prepare: { _ in
                              await NewThreadFixtures.form { form in
                                  form.errorText = "A branch named \(NewThreadFixtures.branch) already exists on Studio."
                              }
                          }),
            FixtureScreen(name: "newthread-dictation-stopped", hosts: NewThreadFixtures.hosts(),
                          routes: NewThreadFixtures.behind, presented: NewThreadFixtures.compose,
                          prepare: { _ in await NewThreadFixtures.dictationStops() },
                          setup: { DictationFixture.on(.installed(bytes: ParakeetModel.downloadBytes)) }),
            FixtureScreen(name: "newthread-offline", hosts: [NewThreadFixtures.hosts()[2]],
                          presented: NewThreadFixtures.compose,
                          prepare: { _ in await NewThreadFixtures.form() }),
        ]
    }
}

enum NewThreadFixtures {
    static let prompt = "Make tool rows show the command or path instead of “complete”, and add a regression test for it."
    static let branch = "worktree/calm-otter-4821"
    static let compose = MobileRoute.newThread(.compose(host: nil))
    /// The thread the iPad board shows behind the sheet.
    static let behind = [MobileRoute.thread(FixtureData.ref(FixtureData.preview))]

    static let shepherd = Space(id: FixtureData.shepherdSpace.id, name: "acme-web", path: "/Users/dev/code/acme-web")
    static let dashboard = Space(id: SpaceID(rawValue: "space-dashboard"), name: "dashboard-web", path: "/Users/dev/code/dashboard-web")
    static let orders = Space(id: FixtureData.shepherdSpace.id, name: "orders-svc", path: "/home/ci/orders-svc")
    /// A working Mac's longer repo list, so Where it runs shows how it scrolls.
    static let moreRepos = ["acme-ui", "ledger-sync", "infra-terraform", "mobile-checkout-experiments", "docs-site", "payments-api",
                            "design-tokens", "data-pipelines"].map {
        Space(id: SpaceID(rawValue: "space-\($0)"), name: $0, path: "/Users/dev/code/\($0)")
    }
    /// A host's catalog across providers, the host's default first.
    static let models = ["anthropic/claude-opus", "anthropic/claude-sonnet", "anthropic/claude-haiku", "openai/gpt-5", "openai/gpt-5-mini",
                         "openai-codex/gpt-5.5-codex", "google/gemini-3-pro", "google/gemini-3-flash", "xai/grok-4",
                         "openrouter/deepseek/deepseek-r2", "ollama/qwen3-coder:32b"]

    /// A working repo's branches, newest commit first: the default base, a branch checked out
    /// in another worktree, remote branches and a few long names.
    static let branches: ChangesBranches = {
        let now = Date().timeIntervalSince1970
        let names: [(String, Bool, String?)] = [
            ("main", false, nil), ("origin/main", true, nil), ("worktree/calm-otter-4821", false, "/Users/dev/.acme/worktrees/calm-otter-4821"),
            ("feat/mobile-new-thread-pickers", false, nil), ("origin/feat/mobile-new-thread-pickers", true, nil),
            ("worktree/brisk-heron-1907", false, "/Users/dev/.acme/worktrees/brisk-heron-1907"),
            ("fix/tool-rows-show-the-command-or-path-instead-of-complete", false, nil), ("origin/release/2.4", true, nil),
            ("feat/ledger-v2", false, nil), ("chore/bump-swift-term", false, nil), ("origin/nightly", true, nil),
            ("spike/duo-fold-aware-composer-layout-experiments", false, nil), ("docs/remote-protocol", false, nil),
            ("origin/release/2.3", true, nil), ("fix/review-scope-menu", false, nil),
        ]
        return ChangesBranches(defaultBase: "origin/main", recents: ["origin/nightly"], branches: names.enumerated().map { index, branch in
            ChangesBranch(name: branch.0, isRemote: branch.1, worktree: branch.2, isCurrent: index == 0,
                          committedAt: now - Double(index) * 5400)
        })
    }()

    /// The boards' hosts where Studio has Kestrel on beside pi (HarnessPicker boards): Kestrel's models with their contexts and
    /// Fast, after pi's.
    static func harnessHosts() -> [FixtureHostData] {
        hosts().enumerated().map { index, host in
            guard index == 0 else { return host }
            var host = host
            let kestrel = ["openai-codex/gpt-6", "openai-codex/gpt-6-mini", "openai-codex/gpt-6-astra", "anthropic/claude-opus-5",
                           "anthropic/claude-sonnet-5", "deepseek/deepseek-v4"].map { "kestrel:" + $0 }
            host.models = ["anthropic/claude-opus-5", "anthropic/claude-sonnet-5", "openai-codex/gpt-6", "openrouter/anthropic/claude-opus-5"]
            host.newThreadModels = host.models + kestrel
            host.contexts = ["anthropic/claude-opus-5": "200K", "anthropic/claude-sonnet-5": "1M", "openai-codex/gpt-6": "400K",
                             "openrouter/anthropic/claude-opus-5": "200K", "kestrel:openai-codex/gpt-6": "400K",
                             "kestrel:openai-codex/gpt-6-mini": "400K", "kestrel:openai-codex/gpt-6-astra": "1M",
                             "kestrel:anthropic/claude-opus-5": "200K", "kestrel:anthropic/claude-sonnet-5": "1M",
                             "kestrel:deepseek/deepseek-v4": "128K"]
            host.serviceTiers = ["openai-codex/gpt-6": ["standard", "fast"], "kestrel:openai-codex/gpt-6": ["standard", "fast"],
                                 "kestrel:openai-codex/gpt-6-astra": ["standard", "fast"]]
            host.thinkingLevels = Dictionary(uniqueKeysWithValues: kestrel.map { ($0, ["low", "medium", "high", "xhigh"]) })
            return host
        }
    }

    /// Studio with every harness off or missing: nothing can be offered.
    static func noHarnessHosts() -> [FixtureHostData] {
        readinessHosts(on: [], models: [], problems: ["pi": "off", "kestrel": "off", "claude": "notInstalled", "codex": "notInstalled",
                                                      "muse": "notInstalled", "antigravity": "notInstalled"], saved: nil)
    }

    /// Studio's saved default is a model of Kestrel's, which isn't signed in; Claude Code runs.
    static func signedOutHosts() -> [FixtureHostData] {
        readinessHosts(on: ["claude", "kestrel"], models: ["claude:anthropic/claude-opus-5", "claude:anthropic/claude-sonnet-5"],
                       problems: ["pi": "off", "kestrel": "signedOut"], saved: "kestrel:openai/gpt-6")
    }

    private static func readinessHosts(on: [String], models: [String], problems: [String: String], saved: String?) -> [FixtureHostData] {
        var hosts = hosts()
        hosts[0].models = []
        hosts[0].names = nil
        hosts[0].newThreadModels = models
        hosts[0].enabledHarnesses = on
        hosts[0].harnessProblems = problems
        hosts[0].reply = { request in
            guard case .creationOptions(let id, _, let cwd, let fetchFirst) = request else { return reply(request) }
            return .creationOptions(id: id, options: RemoteCreationOptions(
                base: cwd == nil ? "" : "origin/main", note: cwd == nil ? "" : "fetched when the thread starts",
                fetchFirst: fetchFirst ?? true, model: saved, thinking: .medium))
        }
        return hosts
    }

    /// The form can't start, says why, and keeps what was typed.
    @MainActor static func readiness(_ what: String, keeps: Bool) async {
        // A model an earlier run of the fixture app picked would stand in for the host's.
        LastNewThreadModel.setOpening("", host: FixtureData.studio)
        await form()
        await FixtureWindows.wait("New thread to say \(what)", seconds: 10) { NewThreadModel.active?.readiness?.card != nil }
        guard let model = NewThreadModel.active, let readiness = model.readiness else { FixtureCheck.fail("New thread form disappeared") }
        guard !model.canSend, model.prompt == prompt, readiness.keepsChoice == keeps else {
            FixtureCheck.fail("New thread would send, or lost the prompt or choice, with \(what)")
        }
        FixtureCheck.report("FIXTURE CHECK ok: New thread can't send with \(what): \(readiness.blocker)")
    }

    /// Studio with Codex on beside pi.
    static func codexHosts() -> [FixtureHostData] {
        hosts().enumerated().map { index, host in
            guard index == 0 else { return host }
            var host = host
            let codex = ["codex:openai/gpt-6", "codex:openai/gpt-6-mini"]
            host.enabledHarnesses = ["pi", "codex"]
            host.models = ["anthropic/claude-opus-5", "anthropic/claude-sonnet-5"]
            host.newThreadModels = host.models + codex
            host.contexts = ["anthropic/claude-opus-5": "200K", "anthropic/claude-sonnet-5": "1M",
                             "codex:openai/gpt-6": "400K", "codex:openai/gpt-6-mini": "400K"]
            host.serviceTiers = ["codex:openai/gpt-6": ["standard", "fast"]]
            host.thinkingLevels = Dictionary(uniqueKeysWithValues: codex.map { ($0, ["low", "medium", "high", "xhigh"]) })
            return host
        }
    }

    /// FixtureData's hosts with the boards' repos, answering creationOptions and listDir.
    /// `oldBuildHost` makes build-01 an older Shepherd: no creation options, worktrees or
    /// images.
    static func hosts(oldBuildHost: Bool = false) -> [FixtureHostData] {
        var hosts = FixtureData.hosts()
        hosts[0].state.spaces = [shepherd, dashboard, FixtureData.orbitSpace] + moreRepos
        hosts[0].models = models
        hosts[0].reply = reply
        hosts[1].state.spaces = [orders]
        hosts[1].reply = oldBuildHost ? oldReply : reply
        return hosts
    }

    @Sendable static func reply(_ request: RemoteRequest) -> RemoteReply? {
        switch request {
        case .creationOptions(let id, _, let cwd, let fetchFirst):
            // As a host answers: the base only when asked for a directory.
            return .creationOptions(id: id, options: RemoteCreationOptions(
                base: cwd == nil ? "" : "origin/main", note: cwd == nil ? "" : "fetched when the thread starts",
                fetchFirst: fetchFirst ?? true, model: "anthropic/claude-opus", thinking: .medium))
        case .creationBranches(let id, _):
            return .agentResult(id: id, result: .changesBranches(branches))
        case .listDir(let id, let path):
            let resolved = path.isEmpty ? "/Users/dev" : path
            return .dirListing(id: id, path: resolved, parent: resolved == "/" ? nil : (resolved as NSString).deletingLastPathComponent,
                               dirs: [".config", ".ssh", "code", "Desktop", "Documents", "Downloads", "go", "notes", "src"])
        default:
            return nil
        }
    }

    @Sendable static func oldReply(_ request: RemoteRequest) -> RemoteReply? {
        if case .hello(let id, _, _, _, _) = request {
            return .helloOk(id: id, protocolVersion: RemoteProtocol.version,
                            capabilities: [RemoteProtocol.nativeThreadCapability, RemoteProtocol.pasteCapability])
        }
        return reply(request)
    }

    @MainActor private static var keyboardObserver: NSObjectProtocol?

    /// Opens the model picker from the first `keyboardWillShow`, inside the window where the sheet and the keyboard race.
    @MainActor static func openModelsOnKeyboard() {
        keyboardObserver = NotificationCenter.default.addObserver(forName: UIResponder.keyboardWillShowNotification,
                                                                  object: nil, queue: nil) { _ in
            MainActor.assumeIsolated {
                keyboardObserver.map(NotificationCenter.default.removeObserver)
                keyboardObserver = nil
                NewThreadModel.active?.panel = .model
            }
        }
    }

    /// Waits for the form and its host's defaults, fills the board's prompt and branch, then
    /// runs `change`.
    @MainActor static func form(_ change: (NewThreadModel) -> Void = { _ in }) async {
        await FixtureWindows.wait("new thread form and online host defaults", seconds: 10) {
            guard let model = NewThreadModel.active else { return false }
            return model.defaults.ready || model.host?.phase.isConnected != true
        }
        guard let model = NewThreadModel.active else { FixtureCheck.fail("New thread form disappeared") }
        model.prompt = prompt
        if model.usesWorktree { model.setBranch(branch) }
        await FixtureWindows.wait("new thread worktree base", seconds: 5) { !model.usesWorktree || model.base.resolved }
        change(model)
    }

    /// The microphone goes while New thread listens: the form says so.
    @MainActor static func dictationStops() async {
        await form()
        guard let model = NewThreadModel.active else { FixtureCheck.fail("New thread form disappeared") }
        SidebarAutomationsCheck.enableAccessibility()
        let microphone = SilentMicrophone()
        MobileDictation.shared.driver.makeEngine = { _ in SilentEngine() }
        MobileDictation.shared.driver.makeMicrophone = { microphone }
        MobileDictation.shared.driver.toggle(DictationComposer(id: MobileDictation.newThreadKey(window: MobileWindowSeed.lone.id), read: { model.prompt }, write: { model.prompt = $0 },
                                                        selection: { nil }, send: {}))
        await FixtureWindows.wait("dictation listening", seconds: 10) { microphone.listening }
        microphone.lose()
        await FixtureWindows.wait("the stopped microphone's line on New thread", seconds: 10) {
            (FixtureWindows.shared.primary?.windows ?? []).contains { window in
                var top = window.rootViewController
                while let next = top?.presentedViewController { top = next }
                guard let top else { return false }
                return NewThreadPopoverCheck.elements(in: top).contains { $0.accessibilityLabel?.contains("The microphone stopped") == true }
            }
        }
        FixtureCheck.report("FIXTURE CHECK ok: New thread says the microphone stopped")
    }

    @MainActor static func exercisePicker() async {
        guard let model = NewThreadModel.active else { FixtureCheck.fail("New thread form disappeared") }
        func check(_ level: ThinkingLevel, _ tier: ServiceTier) async {
            await FixtureCheck.wait("picker and draft to agree on \(level.rawValue), \(tier.title)", seconds: 8) {
                model.thinking == level && model.defaults.serviceTier == tier
                    && TriggerFlowCheck.element(level.rawValue.capitalized)?.accessibilityTraits.contains(.selected) == true
                    && TriggerFlowCheck.element("Fast")?.accessibilityValue == tier.title
            }
            FixtureCheck.report("FIXTURE CHECK ok: picker and draft \(level.rawValue), \(tier.title)")
        }
        await check(.medium, .standard)
        await TriggerFlowCheck.press("High")
        await check(.high, .standard)
        await TriggerFlowCheck.press("Fast")
        await check(.high, .fast)
        await TriggerFlowCheck.press("Medium")
        await check(.medium, .fast)
        await TriggerFlowCheck.press("Fast")
        await check(.medium, .standard)
    }

    /// A small screenshot-like image, prepared as an attached one is.
    @MainActor static func image(_ color: UIColor, name: String) -> NewThreadAttachment? {
        let size = CGSize(width: 320, height: 200)
        let rendered = UIGraphicsImageRenderer(size: size).image { context in
            color.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            UIColor.white.withAlphaComponent(0.6).setFill()
            context.fill(CGRect(x: 24, y: 24, width: 180, height: 16))
            context.fill(CGRect(x: 24, y: 52, width: 240, height: 12))
            context.fill(CGRect(x: 24, y: 72, width: 200, height: 12))
        }
        guard let data = rendered.pngData() else { return nil }
        return NewThreadImages.prepare(data, name: name)
    }
}

/// An open model picker, sheet or popover: at rest, a model row is drawn inside a list at least a touch tall.
@MainActor enum ModelPickerCheck {
    struct Sample: Equatable {
        var lists: [CGRect]
        var rows: Int
    }

    static func run() async {
        SidebarAutomationsCheck.enableAccessibility()
        // Settled: the same lists and rows for 20 polls (about 1 s). The sheet resizes after it appears.
        var last: Sample?
        var steady = 0
        await FixtureWindows.wait("the model picker, presented and settled", seconds: 15) {
            guard let sample = measure() else { steady = 0; last = nil; return false }
            steady = sample == last ? steady + 1 : 0
            last = sample
            return steady >= 20
        }
        guard let sample = last else { FixtureCheck.fail("the model picker closed") }
        FixtureCheck.check(sample.rows > 0, "the model picker draws a model row (\(sample.rows) drawn, lists \(sample.lists.map { Int($0.height) })pt tall)")
    }

    /// Nil until the picker is up with models to draw.
    static func measure() -> Sample? {
        guard let picker = MobileHarnessPicker.active, !picker.loading, let presented, presented.transitionCoordinator == nil,
              let window = presented.view.window else { return nil }
        let names = picker.sections.flatMap(\.rows).map(\.spoken)
        guard !names.isEmpty else { return nil }
        func scrollViews(in view: UIView) -> [UIScrollView] {
            ((view as? UIScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrollViews)
        }
        let screen = UIAccessibility.convertToScreenCoordinates(window.bounds, in: window)
        let lists = scrollViews(in: presented.view).map { UIAccessibility.convertToScreenCoordinates($0.bounds, in: $0).intersection(screen) }
        let rows = NewThreadPopoverCheck.elements(in: presented).filter { element in
            guard let label = element.accessibilityLabel, names.contains(where: label.hasPrefix) else { return false }
            let middle = CGPoint(x: element.accessibilityFrame.midX, y: element.accessibilityFrame.midY)
            return lists.contains { $0.height >= SH.Height.touch && $0.contains(middle) }
        }
        return Sample(lists: lists, rows: rows.count)
    }

    /// The topmost presented controller of the primary scene.
    private static var presented: UIViewController? {
        for window in FixtureWindows.shared.primary?.windows ?? [] {
            var top = window.rootViewController
            while let next = top?.presentedViewController { top = next }
            if let top, top !== window.rootViewController { return top }
        }
        return nil
    }
}

/// An iPad New thread popover as drawn (ipad-ui-3): it opens under its anchor, it is a header and a row tall or
/// more, and nothing in it starts above its top edge. With little room under the anchor it gets shorter, keeps its
/// header and scrolls the rest.
@MainActor enum NewThreadPopoverCheck {
    struct Sample: Equatable, CustomStringConvertible {
        var frame: CGRect
        var preferred: CGSize
        var top: CGFloat
        var arrow: UIPopoverArrowDirection
        var description: String { "frame=\(frame) preferred=\(preferred) first top=\(top) arrow=\(arrow.rawValue)" }
    }

    static func run(_ name: String) async {
        SidebarAutomationsCheck.enableAccessibility()
        // Settled: presented, drawn, and the same sample for 10 polls (about 0.5 s). A popover can resize after it appears.
        var last: Sample?
        var steady = 0
        await FixtureWindows.wait("the \(name) popover, presented and settled", seconds: 10) {
            guard let sample = measure() else { steady = 0; last = nil; return false }
            if sample == last { steady += 1 } else { steady = 0; print("FIXTURE ELEMENT \(name) popover \(sample)") }
            last = sample
            return steady >= 10
        }
        guard let sample = last else { FixtureCheck.fail("the \(name) popover closed") }
        func check(_ ok: Bool, _ what: String) { FixtureCheck.report("FIXTURE CHECK \(ok ? "ok" : "FAILED"): \(what)") }
        check(sample.arrow == .up, "the \(name) popover opens under its anchor, arrow up (arrow \(sample.arrow.rawValue))")
        check(sample.frame.height >= MobileLayout.rowHeight * 2,
              "the \(name) popover is a header and a row tall or more (\(Int(sample.frame.height))pt, preferred \(Int(sample.preferred.height))pt)")
        check(sample.top >= sample.frame.minY - 1,
              "nothing in the \(name) popover starts above its top edge (\(Int(max(0, sample.frame.minY - sample.top)))pt above, popover \(Int(sample.frame.height))pt)")
    }

    static func measure() -> Sample? {
        guard let popover, popover.transitionCoordinator == nil, popover.view.window != nil,
              let top = elements(in: popover).map(\.accessibilityFrame).filter({ !$0.isEmpty }).map(\.minY).min() else { return nil }
        return Sample(frame: UIAccessibility.convertToScreenCoordinates(popover.view.bounds, in: popover.view),
                      preferred: popover.preferredContentSize, top: top,
                      arrow: popover.popoverPresentationController?.arrowDirection ?? .unknown)
    }

    /// The last popover in the primary scene's presentation chains (the New thread sheet presents it).
    static var popover: UIViewController? {
        var found: UIViewController?
        for window in FixtureWindows.shared.primary?.windows ?? [] {
            var top = window.rootViewController
            while let next = top?.presentedViewController {
                if next.modalPresentationStyle == .popover { found = next }
                top = next
            }
        }
        return found
    }

    /// Its drawn accessibility elements. A hidden view draws none (the worktree page hides its navigation bar).
    static func elements(in controller: UIViewController) -> [NSObject] {
        var found: [NSObject] = []
        collect(controller.view, into: &found)
        return found
    }

    private static func collect(_ object: NSObject, into found: inout [NSObject], depth: Int = 0) {
        guard depth < 60 else { return }
        guard let view = object as? UIView else {
            found.append(object)
            for case let item as NSObject in object.accessibilityElements ?? [] { collect(item, into: &found, depth: depth + 1) }
            return
        }
        guard !view.isHidden, view.alpha > 0.01 else { return }
        if view.isAccessibilityElement { found.append(view) }
        if let list = view.accessibilityElements {
            for case let item as NSObject in list { collect(item, into: &found, depth: depth + 1) }
        } else if !view.isAccessibilityElement {
            let count = view.accessibilityElementCount()
            if count != NSNotFound, count > 0 {
                for index in 0..<count {
                    if let item = view.accessibilityElement(at: index) as? NSObject { collect(item, into: &found, depth: depth + 1) }
                }
            }
        }
        for subview in view.subviews { collect(subview, into: &found, depth: depth + 1) }
    }
}
