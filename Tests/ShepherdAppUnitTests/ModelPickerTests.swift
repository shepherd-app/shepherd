import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSessions
import ShepherdUI
import Testing
@testable import ShepherdApp

/// The model picker's catalog and list: derived once per catalog and query, never while drawing.
@Suite("Model picker")
struct ModelPickerTests {
    static let catalog = ModelCatalog([
        PiModelCatalog.Entry(id: "anthropic/claude-opus-4-5", context: "200K"),
        PiModelCatalog.Entry(id: "openai/gpt-5", context: "400K"),
        PiModelCatalog.Entry(id: "anthropic/claude-haiku-4-5", context: "200K", reasoning: false),
        PiModelCatalog.Entry(id: "openrouter/openai/gpt-5-mini", context: "128K"),
    ])

    /// L3: two providers offering one model name are told apart wherever no provider header says
    /// which is which: Recent and the composer's chip.
    @Test func aNameTwoProvidersOfferKeepsItsProviderWhereNoHeaderSaysIt() {
        let catalog = ModelCatalog([
            PiModelCatalog.Entry(id: "cpa/gpt-6-astra"), PiModelCatalog.Entry(id: "openai-codex/gpt-6-astra"),
            PiModelCatalog.Entry(id: "anthropic/claude-opus-4-5"),
        ])
        #expect(catalog.isAmbiguous("cpa/gpt-6-astra") && catalog.isAmbiguous("openai-codex/gpt-6-astra") && !catalog.isAmbiguous("anthropic/claude-opus-4-5"))
        #expect(catalog.title("openai-codex/gpt-6-astra") == "openai-codex/gpt-6-astra" && catalog.title("anthropic/claude-opus-4-5") == "claude-opus-4-5")
        let list = catalog.list(query: "", recent: ["cpa/gpt-6-astra", "anthropic/claude-opus-4-5"], current: nil)
        #expect(list.options.prefix(2).map(\.title) == ["cpa/gpt-6-astra", "claude-opus-4-5"], "Recent spells the ambiguous one out")
        #expect(list.options.dropFirst(2).map(\.title) == ["gpt-6-astra"], "under its provider's header the short name is enough")
        let chip = ModelSettingsSummary(model: "openai-codex/gpt-6-astra", thinking: "medium", thinkingOffered: true, speed: .standard,
                                        speedOffered: false, qualified: true)
        #expect(chip.name == "openai-codex/gpt-6-astra")
        let compact = ModelSettingsSummary(model: "openai-codex/gpt-6-astra-20261001", thinking: nil, thinkingOffered: false, speed: .standard,
                                           speedOffered: false, shortenedName: true, qualified: true)
        #expect(compact.name == "openai-codex/gpt-6-astra", "the narrow chip drops the date, not the provider")
    }

    private func sections(_ list: SHModelList) -> [String] {
        list.rows.compactMap { if case .header(let title) = $0.kind { title } else { nil } }
    }

    @Test func modelsGroupByProviderInCatalogOrder() {
        let list = Self.catalog.list(query: "", recent: [], current: nil)
        #expect(sections(list) == ["anthropic", "openai", "openrouter"])
        #expect(list.options.map(\.id) == ["anthropic/claude-opus-4-5", "anthropic/claude-haiku-4-5", "openai/gpt-5", "openrouter/openai/gpt-5-mini"])
        #expect(list.options.map(\.title) == ["claude-opus-4-5", "claude-haiku-4-5", "gpt-5", "openai/gpt-5-mini"])
        #expect(list.options.first?.note == "200K")
    }

    @Test func recentComesFirstAndLeavesItsProvidersSection() {
        let list = Self.catalog.list(query: "", recent: ["openai/gpt-5", "anthropic/claude-haiku-4-5"], current: "openai/gpt-5")
        #expect(sections(list) == ["Recent", "anthropic", "openrouter"])
        #expect(list.options.prefix(2).map(\.id) == ["openai/gpt-5", "anthropic/claude-haiku-4-5"])
        #expect(list.options.filter { $0.id == "openai/gpt-5" }.count == 1)
        #expect(list.options.filter(\.isCurrent).map(\.id) == ["openai/gpt-5"])
    }

    /// Ids join words with hyphens where people type spaces, so each word typed matches
    /// somewhere in the id ("claude opus", "gpt mini"), in any order, ignoring case.
    @Test(arguments: [("GPT", ["openai/gpt-5", "openrouter/openai/gpt-5-mini"]), ("  opus ", ["anthropic/claude-opus-4-5"]),
                      ("openai/", ["openai/gpt-5", "openrouter/openai/gpt-5-mini"]), ("nothing", []),
                      ("claude opus", ["anthropic/claude-opus-4-5"]), ("gpt mini", ["openrouter/openai/gpt-5-mini"]),
                      ("opus anthropic", ["anthropic/claude-opus-4-5"]), ("claude gpt", [])])
    func aQueryMatchesEachWordAnywhereInTheIdIgnoringCase(query: String, ids: [String]) {
        #expect(Self.catalog.list(query: query, recent: [], current: nil).options.map(\.id) == ids)
    }

    @Test func recentModelsFollowTheQuery() {
        let recent = ["gone/model-x", "openai/gpt-5"]
        #expect(Self.catalog.list(query: "", recent: recent, current: nil).options.prefix(2).map(\.id) == recent)
        #expect(Self.catalog.list(query: "gpt", recent: recent, current: nil).options.map(\.id) == ["openai/gpt-5", "openrouter/openai/gpt-5-mini"])
        #expect(ModelCatalog.empty.list(query: "", recent: recent, current: nil).options.map(\.title) == ["model-x", "gpt-5"])
    }

    @Test func unknownEffortIsNeitherStandardNorNoThinking() throws {
        let id = "claude:anthropic/alias"
        let catalog = ModelCatalog([PiModelCatalog.Entry(id: id)], levels: [id: []])
        let row = try #require(catalog.list(query: "", recent: [], current: nil).options.first)
        #expect(row.subtitle == nil)
        #expect(catalog.model(id)?.levels == [])
    }

    /// Each row's second line lists the levels its model takes (the user's decision over the
    /// board's notes): pi's standard five for a reasoning model, Extra high and Max where
    /// models.json configures them, "No thinking" without reasoning, and nothing else.
    @Test func eachRowListsTheThinkingLevelsItsModelTakes() {
        let catalog = ModelCatalog(Self.catalog.models.map { PiModelCatalog.Entry(id: $0.id, context: $0.context, reasoning: $0.reasoning) },
                                   levels: ["openai/gpt-5": ["off", "minimal", "low", "medium", "high", "xhigh", "max"],
                                            "openrouter/openai/gpt-5-mini": ["off", "low", "medium", "high", "xhigh"]])
        let list = catalog.list(query: "", recent: ["openai/gpt-5", "gone/model-x"], current: nil)
        let subtitles = Dictionary(uniqueKeysWithValues: list.options.map { ($0.id, $0.subtitle) })
        #expect(subtitles["anthropic/claude-opus-4-5"] == "Off, Minimal, Low, Medium, High")
        #expect(subtitles["openai/gpt-5"] == "Off, Minimal, Low, Medium, High, Extra high, Max")
        #expect(subtitles["openrouter/openai/gpt-5-mini"] == "Off, Low, Medium, High, Extra high")
        #expect(subtitles["anthropic/claude-haiku-4-5"] == "No thinking")
        #expect(subtitles["gone/model-x"] == .some(nil), "a model the catalog lacks has no second line")
    }

    @Test func astraRPCLevelsReachTheCurrentPickerWithoutOffOrMinimal() throws {
        let id = "openai-codex/gpt-6.3-astra"
        let fixture = Data(#"{"id":"astra-fixture","type":"response","command":"get_available_thinking_levels","success":true,"data":{"levels":["low","medium","high","xhigh","max"]}}"#.utf8)
        let levels = try #require(JSONDecoder().decode(RPCResponse.self, from: fixture).thinkingLevels)
        let generic = "openai-codex/gpt-6"
        let catalog = ModelCatalog([PiModelCatalog.Entry(id: id), PiModelCatalog.Entry(id: generic)],
                                   levels: [id: ["off", "low", "medium", "high", "max"],
                                            generic: ["off", "low", "medium", "high", "max"]])
        let list = catalog.list(query: "", recent: [], current: id, currentLevels: levels)

        #expect(catalog.model(id)?.levels == ["off", "low", "medium", "high", "max"], "the catalog remains a fallback until Kestrel RPC answers")
        #expect(NativeThinkingLevel.levels(levels).map(\.id) == ["low", "medium", "high", "xhigh", "max"])
        #expect(list.options.first { $0.id == id }?.subtitle == "Low, Medium, High, Extra high, Max")
        #expect(list.options.first { $0.id == generic }?.subtitle == "Off, Low, Medium, High, Max")
    }

    /// The thread's current model shows the levels pi reports for it, which are live; without
    /// them, the catalog's.
    @Test(arguments: [(["off", "low", "medium", "high", "xhigh"], "Off, Low, Medium, High, Extra high"),
                      (["off"], "No thinking"),
                      (nil, "Off, Minimal, Low, Medium, High"),
                      ([], "Off, Minimal, Low, Medium, High")] as [([String]?, String)])
    func theCurrentModelListsTheLevelsPiReports(_ reported: [String]?, _ line: String) {
        let list = Self.catalog.list(query: "", recent: [], current: "anthropic/claude-opus-4-5", currentLevels: reported)
        #expect(list.options.first { $0.id == "anthropic/claude-opus-4-5" }?.subtitle == line)
        #expect(list.options.first { $0.id == "openai/gpt-5" }?.subtitle == "Off, Minimal, Low, Medium, High")
    }

    /// A current model the catalog lacks still shows pi's levels.
    @Test func aCurrentModelTheCatalogLacksShowsPisLevels() {
        let list = Self.catalog.list(query: "", recent: ["gone/model-x"], current: "gone/model-x", currentLevels: ["off", "high"])
        #expect(list.options.first?.subtitle == "Off, High")
    }

    /// A host before `thinking.levels.v1` takes Off to High only, so that is what its rows list.
    @Test func anOlderHostsModelsListOffToHigh() {
        let catalog = ModelCatalog([PiModelCatalog.Entry(id: "a/one"), PiModelCatalog.Entry(id: "a/two", reasoning: false)],
                                   levels: ["a/one": ["off", "minimal", "low", "medium", "high", "max"]], hostTakesAllLevels: false)
        #expect(catalog.model("a/one")?.thinking == "Off, Low, Medium, High")
        #expect(catalog.model("a/two")?.thinking == "No thinking")
    }


    /// New thread's picker where Kestrel is on and pi has the catalog's models.
    private static var harnesses: HarnessModelPicker {
        HarnessModelPicker(entries: catalog.models.map { HarnessModelPicker.Entry(id: $0.id, context: $0.context, fast: $0.fast) }
                           + [HarnessModelPicker.Entry(id: "kestrel:openai-codex/gpt-6", context: "400K", fast: true)])
    }

    @MainActor @Test func modelOnlyFieldsKeepOwnerScopeAndFilterByQualifiedImageCapability() {
        let pi = "openai/gpt", kestrel = "kestrel:openai/gpt"
        var owner = ModelListing(models: [pi], defaultModel: pi, withoutImages: [pi], newThreadModels: [pi, kestrel])
        owner.enabledHarnesses = ["pi", "kestrel"]
        let images = HarnessModelField.catalog(owner, imagesOnly: true, piOnly: false)
        #expect(images.offersModels(.kestrel))
        #expect(!images.offersModels(.pi))
        let state = HarnessPickerState(images, recent: [pi, kestrel], current: kestrel)
        #expect(state.tab == .harness(.kestrel))
        #expect(state.sections.flatMap(\.rows).map(\.id) == [kestrel])
        owner.enabledHarnesses = ["pi"]
        let text = HarnessModelField.catalog(owner, imagesOnly: false, piOnly: false)
        #expect(text.offersModels(.pi))
        #expect(!text.offersModels(.kestrel))
    }

    /// A subagent's model: a thread's own pickers keep offering Antigravity.
    @MainActor @Test func aFieldAntigravityCannotServeOffersEveryOtherHarness() {
        let pi = "openai/gpt", kestrel = "kestrel:openai/gpt", antigravity = "antigravity:google/gemini-pro"
        let listing = ModelListing(models: [pi], defaultModel: pi, newThreadModels: [pi, kestrel, antigravity],
                                   enabledHarnesses: ["pi", "kestrel", "antigravity"])
        let enabled = [pi, kestrel, antigravity].map { HarnessModelPicker.Harness(AgentEngine.parse($0).engine) }
        for on in [nil, enabled] {
            let thread = HarnessModelField.catalog(listing, imagesOnly: false, piOnly: false, enabled: on)
            #expect(thread.offersModels(.antigravity))
            let helper = HarnessModelField.catalog(listing, imagesOnly: false, piOnly: false, offersAntigravity: false, enabled: on)
            #expect(helper.tabs == [.recent, .harness(.pi), .harness(.kestrel)])
            // One saved before still opens the picker, on a harness that can run it.
            let state = HarnessPickerState(helper, recent: [antigravity, kestrel], current: antigravity)
            #expect(state.tab == .harness(.pi))
            state.choose(tab: "recent")
            #expect(state.sections.flatMap(\.rows).map(\.id) == [kestrel])
        }
    }

    /// Settings ▸ Models ▸ Small jobs: Muse Code is on and has models, but can do neither job. A default model still offers it.
    @MainActor @Test func smallJobsOfferOnlyTheHarnessesThatCanDoThem() {
        let pi = "openai/gpt", kestrel = "kestrel:openai/gpt", muse = "muse:meta/spark"
        let listing = ModelListing(models: [pi], defaultModel: pi, withoutImages: [pi], newThreadModels: [pi, kestrel, muse],
                                   enabledHarnesses: ["pi", "kestrel", "muse"])
        let on = [HarnessModelPicker.Harness(.pi), .init(.kestrel), .init(.muse)]
        for enabled in [on, nil] {
            let text = HarnessModelField.catalog(listing, imagesOnly: false, piOnly: false, job: .shortText, enabled: enabled)
            #expect(text.tabs == [.recent, .harness(.pi), .harness(.kestrel)])
            #expect(text.offersModels(.pi) && text.offersModels(.kestrel) && !text.offersModels(.muse))
            let images = HarnessModelField.catalog(listing, imagesOnly: true, piOnly: false, job: .imageReading, enabled: enabled)
            #expect(images.tabs == text.tabs)
            #expect(!images.offersModels(.pi) && images.offersModels(.kestrel) && !images.offersModels(.muse))
            let any = HarnessModelField.catalog(listing, imagesOnly: false, piOnly: false, enabled: enabled)
            #expect(any.offersModels(.muse))
            // A Muse Code model saved before opens the picker on what can do the job, with nothing chosen for it.
            let state = HarnessPickerState(text, recent: [muse, kestrel], current: muse)
            #expect(state.tab == .harness(.pi) && state.current == muse)
            #expect(state.sections.flatMap(\.rows).allSatisfy { !$0.isCurrent })
        }
    }

    @MainActor @Test func projectModelsKeepHarnessSpecificCapabilitiesAndIdentity() async {
        let pi = "provider/shared", kestrel = "kestrel:" + pi
        let listing = ModelListing(models: [pi], defaultModel: pi, thinkingLevels: [pi: ["low", "high"], kestrel: ["low", "medium"]],
                                   serviceTiers: [kestrel: ["standard", "fast"]], newThreadModels: [pi, kestrel], enabledHarnesses: ["pi", "kestrel"])
        let catalog = await ModelCatalog.derive(listing.everyHarness, hostTakesAllLevels: true)
        #expect(catalog.model(kestrel)?.fast == true)
        #expect(catalog.model(pi)?.fast == false)
        var saved: String?, level: String?
        let owner = ProjectConversationModel(current: pi, choose: { id, clamped in
            saved = id; level = clamped
            return id != "missing/model"
        }, chooseThinking: { _ in true })
        #expect(await owner.savePick(kestrel, on: .pi, thinking: "high", catalog: catalog) == kestrel)
        #expect(saved == kestrel && level == "medium")
        #expect(await owner.savePick(kestrel, on: .kestrel, thinking: "medium", catalog: catalog) == pi)
        #expect(saved == kestrel && level == nil)
        #expect(await owner.savePick(pi, on: .kestrel, thinking: "low", catalog: catalog) == "pi:" + pi)
        #expect(saved == pi && level == nil)
        #expect(await owner.savePick("missing/model", on: .pi, thinking: nil, catalog: catalog) == nil)
        #expect(ProjectModelSource.current(saved: kestrel, live: pi, settingsOnly: true, harness: .pi) == kestrel)
        #expect(ProjectModelSource.current(saved: pi, live: pi, settingsOnly: false, harness: .kestrel) == kestrel)
        #expect(ProjectModelSource.current(saved: pi, live: kestrel, settingsOnly: false, harness: .kestrel) == kestrel)
        #expect(ProjectModelSource.current(saved: pi, live: pi, settingsOnly: true, harness: .kestrel) == pi)
        #expect(ProjectModelSource.current(saved: kestrel, live: "pi:" + pi, settingsOnly: false, harness: .kestrel) == pi)
    }

    @MainActor @Test func projectWorkerCatalogRequiresTheExecutorsOriginalBinding() {
        let host = UUID(), binding = UUID()
        let destination = ProjectHostReference.remote(hostID: host, bindingID: binding)
        #expect(ProjectThreadModels.workerHome(owner: .host(host), destination: .local) { _ in nil } == .host(host))
        #expect(ProjectThreadModels.workerHome(owner: .local, destination: destination) { $0 == host ? binding : nil } == .host(host))
        #expect(ProjectThreadModels.workerHome(owner: .local, destination: destination) { _ in UUID() } == nil)
        let owner = LogicalProjectHome.host(UUID())
        #expect(ProjectThreadModels.workerHome(owner: owner, destination: destination) { _ in binding } == owner)
        #expect(ProjectThreadModels.workerHome(owner: .local, destination: nil) { _ in binding } == nil)
    }

    @MainActor @Test func aPickerOpenedBeforeTheModelsArriveFillsIn() {
        let state = HarnessPickerState(nil, recent: ["openai/gpt-5"], current: "kestrel:openai-codex/gpt-6")
        #expect(state.loading && state.sections.isEmpty)
        state.update(Self.harnesses, current: "kestrel:openai-codex/gpt-6")
        #expect(!state.loading)
        #expect(state.tab == .harness(.kestrel), "it opens on the current model's harness")
        #expect(state.rail.map(\.title) == ["Recent", "Pi", "Kestrel"])
        #expect(state.sections.flatMap(\.rows).map(\.id) == ["kestrel:openai-codex/gpt-6"])
        #expect(state.signIn == HarnessModelPicker.signInRow)
    }

    @MainActor @Test func anEarlyClickSurvivesCatalogReplacementUntilDismissed() {
        let both = HarnessModelPicker(entries: [.init(id: "a/m"), .init(id: "kestrel:a/m")])
        let state = HarnessPickerState()
        state.open(both, recent: [], current: "a/m")
        state.choose(tab: "harness:kestrel")
        state.update(nil, current: "a/m")
        state.update(HarnessModelPicker(entries: [.init(id: "a/m")]), current: "a/m")
        #expect(state.tab == .harness(.pi))
        state.update(both, current: "a/m")
        #expect(state.tab == .harness(.kestrel))
        state.open(both, recent: [], current: "a/m")
        #expect(state.tab == .harness(.pi))
    }

    @MainActor @Test func typingRederivesTheListAcrossHarnesses() {
        let state = HarnessPickerState(Self.harnesses, recent: [], current: nil)
        state.query = "gpt"
        #expect(state.sections.map(\.title) == ["Pi · OpenAI", "Pi · OpenRouter", "Kestrel · OpenAI"])
        #expect(state.rail.map(\.count) == [nil, 2, 1])
        #expect(state.signIn == nil, "a search has no sign-in row")
        state.choose(tab: "recent")
        #expect(state.query.isEmpty && state.tab == .recent)
    }

    @MainActor @Test func runningMuseModelIsNotAnAccountCheck() {
        let current = "muse:meta/muse-spark-1.3"
        var listing = ModelListing(models: [], defaultModel: nil, newThreadModels: [], enabledHarnesses: ["muse"])
        func models() -> HarnessModelPicker { HarnessModelPicker(listing: listing.forRunningThread(current: current)) }
        let state = HarnessPickerState(models(), recent: [], current: current)
        #expect(state.sections.first?.rows.first?.isCurrent == true && state.rail.last?.signIn == false)
        listing.failedHarnesses = ["muse"]
        state.update(models(), current: current)
        #expect(state.failure?.retries == true && state.sections.first?.rows.first?.id == current)
        listing.failedHarnesses = nil
        listing.museEmptyReason = .loggedOut
        state.update(models(), current: current)
        #expect(state.rail.last?.signIn == true && state.sections.isEmpty)
    }

    @MainActor @Test func aHarnessWithNothingSignedInShowsItsEmptyPage() {
        let state = HarnessPickerState(HarnessModelPicker(entries: [.init(id: "openai/gpt-5")], on: [.init(.pi), .init(.kestrel)]),
                                       recent: [], current: "openai/gpt-5")
        state.choose(tab: "harness:kestrel")
        #expect(state.empty?.title == "Nothing signed in for Kestrel")
        #expect(state.empty?.action == "Open Settings ▸ Kestrel")
        #expect(state.signIn == nil && state.settingsEngine == .kestrel)
    }

    @MainActor @Test func aHarnessWhoseListFailedOffersToTryAgainUntilItLoads() async {
        let pi = "openai/gpt-5", gemini = "antigravity:google/gemini-pro"
        let on = [HarnessModelPicker.Harness(.pi), .init(.antigravity)]
        let state = HarnessPickerState(HarnessModelPicker(entries: [.init(id: pi)], on: on, failed: [.antigravity]), recent: [], current: pi)
        state.choose(tab: "harness:antigravity")
        #expect(state.empty == SHHarnessEmpty(title: "Antigravity", message: "Couldn't load models", action: "Try again", retries: true))
        #expect(state.rail.last?.signIn == false && state.signIn == nil)

        await state.retry {
            #expect(state.empty?.busy == true)
            await state.retry { Issue.record("one ask at a time") }
        }
        #expect(state.empty?.retries == true && state.empty?.busy == false, "it failed again")

        await state.retry { state.update(HarnessModelPicker(entries: [.init(id: pi), .init(id: gemini)], on: on), current: pi) }
        #expect(state.empty == nil && state.sections.flatMap(\.rows).map(\.id) == [gemini])
    }

    /// A thread on it keeps its own model's Thinking and Speed; signed out, the page is as it was.
    @MainActor @Test func aFailedListKeepsTheSettingsOfAThreadOnThatHarness() {
        let on = [HarnessModelPicker.Harness(.pi), .init(.antigravity)]
        for (failed, keeps) in [([.antigravity], true), ([], false)] as [(Set<AgentEngine>, Bool)] {
            let state = HarnessPickerState(HarnessModelPicker(entries: [.init(id: "openai/gpt-5")], on: on, failed: failed), recent: [],
                                           current: "antigravity:google/gemini-pro")
            #expect(state.tab == .harness(.antigravity) && state.empty?.keepsSettings == keeps)
        }
    }

    /// The picker under a page's card takes the room down to the page's bottom; only where that is short of its least height and
    /// there is more above does it open over the card, with that room.
    @Test func thePickerTakesTheRoomUnderTheCardAndOpensAboveOnlyWhereThatIsShort() {
        var room = PickerRoom()
        room.below = 330
        room.above = 230
        #expect(!room.opensAbove && room.maxHeight == 330)
        room.below = SHHarnessPickerMetrics.leastHeight - 1
        room.above = 400
        #expect(room.opensAbove && room.maxHeight == 400)
        room.above = room.below - 1
        #expect(!room.opensAbove && room.maxHeight == room.below)
    }
}
