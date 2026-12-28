import Foundation
import SwiftUI
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport
import ShepherdUI
@testable import ShepherdApp

/// The model picker with its harness rail (HarnessPicker boards), from the real data path: New thread over a listing where
/// Kestrel is on beside pi, its search, a harness with nothing signed in, many harnesses, and an existing thread's, which offers every harness too.
@MainActor
@Suite("Harness model picker previews", .serialized, .mainActorExclusive, .enabled(if: Preview.enabled && !Preview.liveModel, "set SHEPHERD_PREVIEW_DIR (without SHEPHERD_LIVE_MODEL) to render previews"))
struct HarnessPickerPreviewTests {
    /// The boards' models: pi's, then Kestrel's, led by its id.
    static let pi: [(String, String, Bool)] = [
        ("anthropic/claude-opus-5", "200K", false), ("anthropic/claude-sonnet-5", "1M", false), ("anthropic/claude-haiku-5", "200K", false),
        ("openai-codex/gpt-6", "400K", true), ("openai-codex/gpt-6-mini", "400K", false),
        ("openrouter/anthropic/claude-opus-5", "200K", false), ("openrouter/deepseek/deepseek-v4", "128K", false),
    ]
    static let kestrel: [(String, String, Bool)] = [
        ("kestrel:openai-codex/gpt-6", "400K", true), ("kestrel:openai-codex/gpt-6-mini", "400K", false),
        ("kestrel:openai-codex/gpt-6-astra", "1M", true), ("kestrel:anthropic/claude-opus-5", "200K", false),
        ("kestrel:anthropic/claude-sonnet-5", "1M", false), ("kestrel:deepseek/deepseek-v4", "128K", false),
    ]

    /// This Mac's listing: pi's models, and with `kestrel` what New thread offers of Kestrel's.
    static func listing(kestrel: Bool) -> ModelListing {
        let all = pi + (kestrel ? Self.kestrel : [])
        var levels: [String: [String]] = [:]
        for (id, _, _) in all { levels[id] = id.hasPrefix("kestrel:") ? ["low", "medium", "high", "xhigh"] : ["off", "low", "medium", "high"] }
        return ModelListing(models: pi.map(\.0), defaultModel: "anthropic/claude-opus-5", thinkingLevels: levels,
                            serviceTiers: Dictionary(uniqueKeysWithValues: all.filter(\.2).map { ($0.0, ["standard", "fast"]) }),
                            contexts: Dictionary(uniqueKeysWithValues: all.map { ($0.0, $0.1) }),
                            newThreadModels: kestrel ? all.map(\.0) : nil)
    }

    /// The New thread page with the picker open: Kestrel's models (PickerMac, PickerMacDark), a search across both harnesses
    /// (PickerMacSearch), and Kestrel on with nothing signed in (PickerMacEmpty).
    @Test(arguments: ["kestrel", "search", "empty"])
    func newThreadPicker(_ state: String) async throws {
        let empty = state == "empty"
        let listing = Self.listing(kestrel: !empty)
        let workspace = try PreviewWorkspace(modelCatalog: { listing })
        defer { workspace.stop() }
        let vm = workspace.vm
        // Kestrel on with nothing signed in: the host lists none of its models. With them, the listing names Kestrel.
        if empty { vm.settings.harnesses = ["kestrel": true] }
        try await workspace.seed(ShepherdState(spaces: [Space(name: "acme-web", path: workspace.dir.path)]))
        vm.openNewThread()
        try await eventuallyOnMain("creation model controls to load") { !vm.newThread.loadingDefaults && vm.newThread.harnessPicker != nil }
        vm.newThread.setModel(empty ? "anthropic/claude-opus-5" : "kestrel:openai-codex/gpt-6")
        vm.newThread.setThinking(empty ? .high : .medium)
        vm.newThread.prompt = "Add a retry budget to the payments webhook worker, and cover the give-up path with a test."
        try await Preview.render("harness-picker-new-thread-\(state)", size: CGSize(width: 1100, height: 860)) {
            NewThreadPage(vm: vm, chrome: PageHeaderChrome(), settingsOpen: true, modelQuery: state == "search" ? "opus" : "",
                          modelTab: empty ? "harness:kestrel" : nil)
        }
    }

    /// Kestrel with no provider signed in: it answers, and has nothing to offer.
    private struct SignedOutKestrel: AgentHarness {
        let id = AgentEngine.kestrel, name = "Kestrel", note = "Experimental"
        func models() -> ModelListing { ModelListing(models: [], defaultModel: nil) }
        func runs(_ config: NewAgentConfig) -> Bool { true }
        func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch) throws -> SessionCommand {
            SessionCommand(argv: ["/bin/sh", "-c", "sleep 30"], env: [:])
        }
    }

    /// New thread that can't start (HarnessReadyMac): no harness on, and a saved model whose harness isn't signed in. At rest and with
    /// the picker open on why.
    @Test(arguments: ["none", "signin"])
    func newThreadReadiness(_ state: String) async throws {
        let listing = Self.listing(kestrel: false)
        let workspace = try PreviewWorkspace(modelCatalog: { listing })
        defer { workspace.stop() }
        let vm = workspace.vm
        // Another preview's last model would be this one's saved choice.
        LastNewThreadModel.setOpening("", host: nil)
        workspace.server.harnesses[.kestrel] = SignedOutKestrel()
        let on = state == "none" ? ["pi": false] : ["pi": true, "kestrel": true]
        vm.settings.harnesses = on
        if state == "signin" { vm.settings.defaultModel = "kestrel:openai/gpt-6" }
        try await workspace.seed(ShepherdState(spaces: [Space(name: "acme-web", path: workspace.dir.path)]))
        workspace.server.setHarnesses(on)
        vm.openNewThread()
        let title = state == "none" ? "No harness is set up on this Mac" : "Kestrel isn’t signed in to OpenAI on this Mac"
        try await eventuallyOnMain("New thread to say why it can't start") { vm.newThread.readiness(vm)?.card?.title == title }
        vm.newThread.prompt = "Add a retry budget to the payments webhook worker, and cover the give-up path with a test."
        for open in [false, true] {
            try await Preview.render("harness-ready-\(state)\(open ? "-picker" : "")", size: CGSize(width: 1100, height: 760)) {
                NewThreadPage(vm: vm, chrome: PageHeaderChrome(), settingsOpen: open)
            }
        }
        #expect(vm.newThread.prompt.hasPrefix("Add a retry budget") && workspace.server.state.agents.isEmpty)
    }

    @Test func modelOnlySettings() async throws {
        let catalog = HarnessModelField.catalog(Self.listing(kestrel: true), imagesOnly: false, piOnly: false)
        for (key, reset) in [("automatic", "Automatic"), ("inherit", "Inherit from the thread")] {
            let state = HarnessPickerState(catalog, recent: [], current: "kestrel:openai-codex/gpt-6")
            try await Preview.render("settings-model-picker-\(key)", size: CGSize(width: 600, height: 448)) {
                HarnessPicker(state: state, thinking: [], currentThinking: nil, speeds: [], currentSpeed: "",
                              resetTitle: reset, choose: { _ in }, chooseThinking: { _ in }, chooseSpeed: { _ in },
                              openSettings: { _ in }, close: {})
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.sh.bgWindow)
            }
        }
    }

    @Test(arguments: ["recent", "harness:claude"])
    func logoRail(_ tab: String) async throws {
        let models = HarnessModelPicker(entries: (Self.pi + Self.kestrel).map {
            .init(id: $0.0, context: $0.1, fast: $0.2)
        }, on: [.init(.pi), .init(AgentEngine(rawValue: "claude")), .init(.kestrel)])
        let recent = [Self.kestrel[0].0, Self.pi[0].0, Self.kestrel[3].0, Self.pi[1].0]
        let state = HarnessPickerState(models, recent: recent, current: Self.pi[0].0)
        state.choose(tab: tab)
        let name = tab == "recent" ? "recent" : "signed-out"
        try await Preview.render("harness-picker-\(name)", size: CGSize(width: 600, height: 470)) {
            HarnessPicker(state: state, thinking: Self.levels(["low", "medium", "high"]), currentThinking: "high",
                          speeds: Self.speeds, currentSpeed: "standard", choose: { _ in }, chooseThinking: { _ in },
                          chooseSpeed: { _ in }, openSettings: { _ in }, close: {})
                .padding(SH.Space.xxl)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Color.sh.bgWindow)
        }
    }

    @Test(arguments: ["failed", "rejected", "loggedOut", "unknown", "running"])
    func museAccess(_ page: String) async throws {
        let listing = ModelListing(models: [], defaultModel: nil, enabledHarnesses: ["muse"],
                                   failedHarnesses: page == "failed" ? ["muse"] : nil,
                                   museEmptyReason: ModelListing.MuseEmptyReason(rawValue: page))
        let current = page == "running" ? "muse:meta/muse-spark-1.3" : nil
        let models = HarnessModelPicker(listing: listing.forRunningThread(current: current))
        let state = HarnessPickerState(models, recent: [], current: current)
        state.choose(tab: "harness:muse")
        try await Preview.render("harness-picker-muse-" + page, size: CGSize(width: 600, height: 470)) {
            HarnessPicker(state: state, thinking: [], currentThinking: "high", speeds: Self.speeds,
                          currentSpeed: "standard", choose: { _ in }, chooseThinking: { _ in },
                          chooseSpeed: { _ in }, openSettings: { _ in }, close: {})
                .padding(SH.Space.xxl)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Color.sh.bgWindow)
        }
    }

    /// Antigravity's page of the picker: with models, signed out, its list not read, and that list being asked for again.
    @Test(arguments: ["models", "signed-out", "failed", "retrying"])
    func antigravity(_ page: String) async throws {
        // agy reports no context sizes.
        let gemini = page == "models" ? ["antigravity:google/gemini-4-pro", "antigravity:google/gemini-4-flash"] : []
        let names = ["antigravity:google/gemini-4-pro": "Gemini 4 Pro", "antigravity:google/gemini-4-flash": "Gemini 4 Flash"]
        let models = HarnessModelPicker(entries: gemini.map { HarnessModelPicker.Entry(id: $0, name: names[$0]) }
                                            + Self.pi.map { HarnessModelPicker.Entry(id: $0.0, context: $0.1, fast: $0.2) },
                                        on: [.init(.pi), .init(.antigravity)],
                                        failed: ["failed", "retrying"].contains(page) ? [.antigravity] : [])
        let state = HarnessPickerState(models, recent: [], current: Self.pi[0].0)
        state.choose(tab: "harness:antigravity")
        let asking: Task<Void, Never>? = page == "retrying" ? Task { await state.retry { try? await Task.sleep(for: .seconds(600)) } } : nil
        defer { asking?.cancel() }
        if asking != nil { try await eventuallyOnMain("the page to say it is loading") { state.empty?.busy == true } }
        // The busy words show only once the wait is long enough to notice (`shOnLongWait`), counted from each window's first frame.
        var shown: ContinuousClock.Instant?
        let noticed: @MainActor () -> Bool = { page != "retrying" || shown.map { ContinuousClock.now - $0 > .seconds(3) } == true }
        try await Preview.render("harness-picker-antigravity" + (page == "models" ? "" : "-" + page), size: CGSize(width: 600, height: 470),
                                 ready: noticed) {
            let _ = { shown = .now }()
            HarnessPicker(state: state, thinking: Self.levels(["low", "medium", "high"]), currentThinking: "high",
                          speeds: Self.speeds, currentSpeed: "standard", choose: { _ in }, chooseThinking: { _ in },
                          chooseSpeed: { _ in }, openSettings: { _ in }, close: {})
                .padding(SH.Space.xxl)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Color.sh.bgWindow)
        }
    }

    /// Five harnesses (PickerMacMany): Codex chosen with Fast, one on with nothing signed in.
    @Test func manyHarnesses() async throws {
        let entries = [("codex:openai-codex/gpt-6-codex", "400K", true), ("codex:openai-codex/gpt-6", "400K", true),
                       ("codex:openai-codex/gpt-6-mini", "400K", false)]
            + Self.pi + Self.kestrel
        let models = HarnessModelPicker(entries: entries.map { HarnessModelPicker.Entry(id: $0.0, context: $0.1, fast: $0.2) }
                                            + [HarnessModelPicker.Entry(id: "antigravity:google/gemini-4-pro")],
                                        on: [.init(.pi), .init(.kestrel), .init(id: AgentEngine(rawValue: "codex"), name: "Codex"),
                                             .init(id: AgentEngine(rawValue: "muse"), name: "Meta Muse"),
                                             .init(id: AgentEngine(rawValue: "antigravity"), name: "Antigravity")])
        let state = HarnessPickerState(models, recent: [], current: "codex:openai-codex/gpt-6-codex")
        try await Preview.render("harness-picker-many", size: CGSize(width: 600, height: 470)) {
            HarnessPicker(state: state, thinking: Self.levels(["low", "medium", "high", "xhigh"]), currentThinking: "high",
                          speeds: Self.speeds, currentSpeed: "fast", choose: { _ in }, chooseThinking: { _ in }, chooseSpeed: { _ in },
                          openSettings: { _ in }, close: {})
                .padding(SH.Space.xxl)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Color.sh.bgWindow)
        }
    }

    /// Codex beside pi: its models, then signed out, with none and the way to sign in, then
    /// with its list not read, with none and with the models it had. A Codex that is missing or too old
    /// is not offered at all (`settings-codex-missing`, `settings-codex-old`).
    @Test(arguments: ["on", "signed-out", "failed", "failed-kept"])
    func codexRail(_ state: String) async throws {
        let codex = ["on", "failed-kept"].contains(state) ? [("codex:openai/gpt-6", "400K", true), ("codex:openai/gpt-6-mini", "400K", false)] : []
        let models = HarnessModelPicker(entries: (codex + Self.pi).map { .init(id: $0.0, context: $0.1, fast: $0.2) },
                                        on: [.init(.pi), .init(id: .codex, name: "Codex")], failed: state.hasPrefix("failed") ? [.codex] : [])
        let picker = HarnessPickerState(models, recent: [], current: codex.first?.0 ?? Self.pi[0].0)
        picker.choose(tab: "harness:codex")
        try await Preview.render("harness-picker-codex-\(state)", size: CGSize(width: 600, height: 470)) {
            HarnessPicker(state: picker, thinking: Self.levels(["low", "medium", "high", "xhigh"]), currentThinking: "medium",
                          speeds: Self.speeds, currentSpeed: "standard", choose: { _ in }, chooseThinking: { _ in },
                          chooseSpeed: { _ in }, openSettings: { _ in }, close: {})
                .padding(SH.Space.xxl)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Color.sh.bgWindow)
        }
    }

    /// A running pi thread's composer: the same rail as New thread's, opening on the thread's harness, Kestrel's models a pick
    /// away (a thread switches harness with its model).
    @Test func existingThread() async throws {
        let fixture = ThreadFixture(Threads.idle)
        defer { fixture.store.stop() }
        let entries = Self.pi.map { PiModelCatalog.Entry(id: $0.0, context: $0.1, reasoning: true) }
        let tiers = Dictionary(uniqueKeysWithValues: Self.pi.filter(\.2).map { ($0.0, ["standard", "fast"]) })
        let context = ModelPickerContext(harnesses: [.init(.pi), .init(.kestrel)], openSettings: { _, _ in },
                                         listing: { ModelListing(models: [], defaultModel: nil) })
        final class Opened { var at: Date? }
        let opened = Opened()
        try await Preview.render("harness-picker-existing-thread", size: CGSize(width: 1000, height: 820), ready: {
            guard fixture.store.ready else { return false }
            if opened.at == nil {
                opened.at = Date()
                fixture.commands.send(.modelPicker, to: "preview")
            }
            return Date().timeIntervalSince(opened.at ?? Date()) > ThreadPreviewTests.motionAtRest
        }) {
            let _ = opened.at = nil
            fixture.thread(listModels: { ModelCatalog(entries, serviceTiers: tiers) })
                .environment(\.modelPickerContext, context)
                .environment(\.threadModelListing, { Self.listing(kestrel: true) })
        }
    }

    static func levels(_ ids: [String]) -> [SHThinkingOption] {
        NativeThinkingLevel.levels(ids).map { SHThinkingOption(id: $0.id, title: $0.title, note: $0.note) }
    }

    static let speeds = [ServiceTier.standard, .fast].map {
        SHSpeedOption(id: $0.rawValue, title: $0.title, detail: $0.summary, boosted: $0 != .standard)
    }
}
