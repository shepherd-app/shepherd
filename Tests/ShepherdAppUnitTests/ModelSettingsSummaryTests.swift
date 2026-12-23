import ShepherdCore
import ShepherdSessions
import ShepherdUI
import Testing
@testable import ShepherdApp

/// What the composer's one model-settings button says, and which models carry the Fast mark.
@Suite("Model settings summary")
struct ModelSettingsSummaryTests {
    private func summary(speed: ServiceTier, speedOffered: Bool = true, thinking: String? = "medium", thinkingOffered: Bool = true,
                         model: String = "anthropic/claude-opus", shortened: Bool = false, compact: Bool = false) -> ModelSettingsSummary {
        ModelSettingsSummary(model: model, thinking: thinking, thinkingOffered: thinkingOffered, speed: speed, speedOffered: speedOffered,
                             shortenedName: shortened, dropsThinking: compact)
    }


    /// The button shows what the model's harness calls it, in each size; a name two providers share keeps its provider.
    @Test func theButtonShowsTheModelsNameWhereItsHarnessGivesOne() {
        func named(shortened: Bool = false, qualified: Bool = false) -> String {
            ModelSettingsSummary(model: "anthropic/claude-opus-4-5-20251101", thinking: nil, thinkingOffered: false, speed: .standard,
                                 speedOffered: false, shortenedName: shortened, qualified: qualified, displayName: "Claude Opus 4.5").name
        }
        #expect(named() == "Opus 4.5")
        #expect(named(shortened: true) == "Opus 4.5")
        #expect(named(qualified: true) == "Opus 4.5 · Anthropic")
        #expect(summary(speed: .standard, model: "anthropic/claude-opus-4-5-20251101", shortened: true).name == "Opus 4.5-20251101",
                "without a name the id is spelled the same way and keeps its release")
    }

    /// An agent can keep Fast for when it comes back to a model that takes it: on a model with no
    /// raised tier the button shows nothing of it.
    @Test func aModelWithoutAFastTierNeverShowsTheBolt() {
        let plain = summary(speed: .fast, speedOffered: false)
        #expect(plain.fast == false && plain.value == "Medium")
    }

    @Test func theLevelFollowsTheModelAndNeverShowsForOneWithoutThinking() {
        #expect(summary(speed: .standard).thinking == "Medium")
        #expect(summary(speed: .standard, thinking: "xhigh").thinking == "Extra high")
        #expect(summary(speed: .standard, thinkingOffered: false).thinking == nil)
        #expect(summary(speed: .standard, thinking: nil).thinking == nil)
    }

    @Test func theCompactSizeDropsTheLevelFromTheLabelButVoiceOverStillHearsIt() {
        let compact = summary(speed: .fast, compact: true)
        #expect(compact.thinking == nil && compact.fast)
        #expect(compact.value == "Medium, Fast")
        #expect(summary(speed: .standard).value == "Medium")
        #expect(summary(speed: .standard, thinkingOffered: false, model: "x/y").value == "")
    }

    @Test(arguments: [
        ("anthropic/claude-opus-4-5", false, "Opus 4.5"),
        ("anthropic/claude-sonnet-4-5-20250929", true, "Sonnet 4.5-20250929"),
        ("anthropic/claude-sonnet-4-5-20250929", false, "Sonnet 4.5-20250929"),
        ("provider/other-20250929", true, "other"),
    ] as [(String, Bool, String)])
    func compactClaudeNamesKeepTheirReleaseWhileOtherNarrowNamesDropIt(model: String, shortened: Bool, name: String) {
        #expect(summary(speed: .standard, model: model, shortened: shortened).name == name)
    }

    @Test func modelNamesAreLabelsNotSelectionIDs() {
        let id = "anthropic/claude-opus-5-6"
        let catalog = ModelCatalog([PiModelCatalog.Entry(id: id)], names: [id: "Opus 5.6"])
        #expect(catalog.title(id) == "Opus 5.6")
        for query in ["opus 5.6", id] {
            let options = catalog.list(query: query, recent: [id], current: id).options
            #expect(options.map(\.id) == [id])
            #expect(options.map(\.title) == ["Opus 5.6"])
        }
    }

    // MARK: The catalog's Fast flag

    private static let entries = [
        PiModelCatalog.Entry(id: "openai/gpt-5", context: "400K"),
        PiModelCatalog.Entry(id: "anthropic/claude-opus", context: "200K"),
        PiModelCatalog.Entry(id: "openai/gpt-5-mini", context: "400K"),
    ]
    private static let tiers = ["openai/gpt-5": ["standard", "fast"], "openai/gpt-5-mini": ["standard"]]

    @Test func onlyAModelThatOffersARaisedTierIsMarkedFast() {
        let catalog = ModelCatalog(Self.entries, serviceTiers: Self.tiers)
        #expect(catalog.models.map(\.fast) == [true, false, false])
        #expect(ModelCatalog(Self.entries).models.map(\.fast) == [false, false, false], "a host that says nothing marks nothing")
    }


    @Test func theSettingsPopoverMarksTheCurrentModelByTheThreadAndTheOthersByTheCatalog() {
        let catalog = ModelCatalog(Self.entries, serviceTiers: Self.tiers)
        let choices = ModelCatalog.settingsModels(catalog: catalog, current: "anthropic/claude-opus", recent: ["openai/gpt-5"],
                                                  currentOffersFast: false)
        #expect(choices.map(\.fast) == [false, true])
        let swapped = ModelCatalog.settingsModels(catalog: catalog, current: "openai/gpt-5", recent: ["anthropic/claude-opus"],
                                                  currentOffersFast: true)
        #expect(swapped.map(\.fast) == [true, false])
        let unlisted = ModelCatalog.settingsModels(catalog: catalog, current: "openai/gpt-5", recent: [], currentOffersFast: false)
        #expect(unlisted.map(\.fast) == [false], "the thread says whether its own model offers Fast, whatever the catalog holds")
    }
}
