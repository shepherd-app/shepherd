import Foundation
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdRemote
import Testing

/// Whether New thread can start on what its form holds, and what it says when it can't (HarnessReadyReasons).
@Suite("New thread readiness")
struct NewThreadReadinessTests {
    private typealias Choice = NewThreadReadiness.Choice

    private func listing(_ models: [String], on: [String] = ["pi", "kestrel"], problems: [String: String]? = [:]) -> ModelListing {
        ModelListing(models: models.filter { AgentEngine.parse($0).engine == .pi }, defaultModel: nil, newThreadModels: models,
                     enabledHarnesses: on, harnessProblems: problems)
    }

    private func readiness(_ choice: Choice, _ listing: ModelListing?, levels: [ThinkingLevel] = [], installs: Bool = false) -> NewThreadReadiness? {
        NewThreadReadiness(choice, listing: listing, levels: levels, host: "Studio", installs: installs)
    }

    @Test func onlyVerifiedOffersStart() {
        let choice = Choice(model: "kestrel:openai/gpt-6", picked: true)
        #expect(readiness(choice, listing(["kestrel:openai/gpt-6"])) == nil)
        #expect(readiness(choice, nil)?.card?.actions == [.tryAgain])
        let pi = Choice(model: "pi:openai/x", picked: false)
        let old = ModelListing(models: [pi.model], defaultModel: pi.model)
        #expect(readiness(pi, old) == nil, "a bare listing is pi-only, then and now")
        #expect(readiness(pi, listing([pi.model], problems: nil)) == nil)
        var stale = listing([pi.model])
        stale.failedHarnesses = ["pi"]
        #expect(readiness(pi, stale)?.card?.actions.first == .tryAgain)
        #expect(readiness(pi, listing([pi.model], problems: ["pi": "unreadable"]))?.card?.actions.first == .tryAgain)
    }

    /// A host from before per-harness problems (one that advertises harnesses but omits them): a verified listing
    /// admits what it offers, with why from its other fields, while an unverified one still can't start.
    @Test func aHostWithoutHarnessProblemsAdmitsOnlyVerifiedOffers() throws {
        let choice = Choice(model: "kestrel:openai/gpt-6", picked: true)
        let host = listing(["kestrel:openai/gpt-6", "anthropic/claude-opus-5"], problems: nil)
        #expect(readiness(choice, host) == nil)
        #expect(readiness(choice, nil)?.card?.title == "Couldn’t verify models on Studio")
        #expect(readiness(choice, nil)?.card?.actions == [.tryAgain])
        let off = listing(["anthropic/claude-opus-5"], on: ["pi"], problems: nil)
        let offCard = try #require(readiness(choice, off)?.card)
        #expect(offCard.title == "Kestrel is off on Studio" && offCard.actions.first == .turnOn(.kestrel))
        let out = listing(["anthropic/claude-opus-5"], problems: nil)
        #expect(readiness(choice, out)?.card?.actions.first == .signIn(.kestrel, provider: "OpenAI"))
        var failed = out
        failed.failedHarnesses = ["kestrel"]
        let unread = try #require(readiness(choice, failed)?.card)
        #expect(unread.title == "Couldn’t load Kestrel’s models" && unread.actions == [.tryAgain, .chooseModel])
    }

    @Test func explicitThinkingSurvivesIncompatibleModelsAndCatalogChanges() {
        let choice = Choice(model: "openai/x", picked: true, requestedThinking: .high)
        let host = listing([choice.model])
        #expect(readiness(choice, host, levels: [.high]) == nil)
        #expect(readiness(choice, host, levels: [.medium])?.card?.actions.first == .chooseThinking)
        #expect(readiness(choice, host, levels: [])?.card?.actions == [.chooseModel])
        #expect(readiness(Choice(model: choice.model, picked: true, requestedThinking: .medium), host, levels: [.medium]) == nil)
    }

    @Test func nothingChosenAsksForAModelAndNamesNone() throws {
        let asked = try #require(readiness(Choice(model: "", picked: false), listing(["anthropic/claude-opus-5"])))
        #expect(asked.card == nil && !asked.keepsChoice && asked.blocker == "Choose a model that can run")
    }

    @Test func noHarnessSaysSoWithOneWayForward() throws {
        let none = listing([], on: [], problems: ["pi": "notInstalled", "kestrel": "off"])
        let away = try #require(readiness(Choice(model: "", picked: false), none)?.card)
        #expect(away.title == "No harness is set up on Studio" && away.actions == [.setUpHarnesses])
        #expect(away.message.contains("use Shepherd on that Mac"))
        let here = try #require(readiness(Choice(model: "", picked: false), none, installs: true)?.card)
        #expect(here.message.contains("Your message stays in the composer."))
    }

    @Test(arguments: [
        ("signedOut", "Kestrel isn’t signed in to OpenAI on Studio", "Needs sign-in", ["Sign in to OpenAI", "Choose model"]),
        ("off", "Kestrel is off on Studio", "Off", ["Turn on Kestrel", "Choose model"]),
        ("notInstalled", "Kestrel isn’t installed on Studio", "Not installed", ["Choose model"]),
        ("unreadable", "Couldn’t load Kestrel’s models", "Not loaded", ["Try again", "Choose model"]),
    ])
    func aSavedChoiceThatCannotRunStaysWithWhyAndHow(_ problem: String, _ title: String, _ note: String, _ actions: [String]) throws {
        let host = listing(["anthropic/claude-opus-5"], problems: ["kestrel": problem])
        let blocked = try #require(readiness(Choice(model: "kestrel:openai/gpt-6", picked: false), host))
        #expect(blocked.keepsChoice && blocked.rowNote == note && blocked.blocker == title)
        #expect(blocked.card?.title == title && blocked.card?.actions.map(\.title) == actions)
    }

    @Test func aModelItsHarnessDroppedIsNotReplaced() throws {
        let host = listing(["kestrel:openai/gpt-7", "anthropic/claude-opus-5"])
        let gone = try #require(readiness(Choice(model: "kestrel:openai/gpt-6", picked: true), host))
        #expect(gone.card?.title == "Kestrel no longer offers gpt-6" && gone.card?.actions == [.chooseModel])
        // Nothing else of its provider: that provider isn't signed in there.
        let other = try #require(readiness(Choice(model: "kestrel:google/gemini", picked: true), host))
        #expect(other.card?.actions.first == .signIn(.kestrel, provider: "Google"))
    }

    @Test func aBareDefaultTwoHarnessesOfferAsksWhichAndAPickDoesNot() throws {
        let host = listing(["openai/gpt-6", "kestrel:openai/gpt-6"])
        let both = try #require(readiness(Choice(model: "openai/gpt-6", picked: false), host))
        #expect(both.card?.actions == [.use("openai/gpt-6"), .use("kestrel:openai/gpt-6")])
        #expect(both.card?.actions.map(\.title) == ["Use Pi", "Use Kestrel"])
        #expect(readiness(Choice(model: "openai/gpt-6", picked: true), host) == nil)
        let explicit = Choice(model: "pi:openai/gpt-6", picked: false)
        #expect(explicit.model == "openai/gpt-6" && explicit.picked && readiness(explicit, host) == nil)
    }

    @Test func aSavedLevelTheModelLacksAsks() throws {
        let host = listing(["kestrel:openai/gpt-6"])
        let saved = Choice(model: "kestrel:openai/gpt-6", picked: false, savedThinking: .xhigh)
        #expect(try #require(readiness(saved, host, levels: [.low, .medium])).card?.actions == [.chooseThinking, .chooseModel])
        #expect(readiness(saved, host, levels: [.xhigh]) == nil && readiness(saved, host) == nil)
    }

    @Test func aPiRowIsNamedOnlyToAHostThatTellsHarnessesApart() {
        #expect(NewThreadReadiness.launchModel("openai/gpt-6", listing: listing(["openai/gpt-6"])) == "pi:openai/gpt-6")
        #expect(NewThreadReadiness.launchModel("kestrel:openai/gpt-6", listing: listing([])) == "kestrel:openai/gpt-6")
        #expect(NewThreadReadiness.launchModel("openai/gpt-6", listing: listing([], problems: nil)) == "openai/gpt-6")
        #expect(NewThreadReadiness.launchModel("", listing: listing([])) == "")
    }

    @Test func thePickerListsAHarnessThatIsOffOnlyForTheSavedChoice() throws {
        let host = listing(["anthropic/claude-opus-5"], on: ["pi"], problems: ["kestrel": "off"])
        let plain = HarnessModelPicker(listing: host)
        #expect(plain.harnesses.map(\.id) == [.pi])
        let saved = "kestrel:openai/gpt-6"
        let kept = plain.keeping(saved, readiness: readiness(Choice(model: saved, picked: false), host))
        #expect(kept.harnesses.map(\.id) == [.pi, .kestrel])
        #expect(kept.openingTab(current: saved) == .harness(.kestrel))
        #expect(kept.rail().last?.warning == "Off")
        let row = try #require(kept.sections(tab: .harness(.kestrel), current: saved).first?.rows.first)
        #expect(row.id == saved && row.isCurrent && row.unavailable && row.context == "Off")
        #expect(kept.card(on: .harness(.kestrel)) != nil && kept.card(on: .harness(.pi)) == nil && kept.card(on: .recent) == nil)
    }

    @Test func withNoHarnessThePickerIsItsCardAlone() {
        let host = listing([], on: [], problems: [:])
        let picker = HarnessModelPicker(listing: host).keeping("", readiness: readiness(Choice(model: "", picked: false), host))
        #expect(picker.rail().isEmpty && picker.card(on: .recent)?.actions == [.setUpHarnesses])
    }
}

/// What a start that failed for a cause its host names says and offers.
@Suite("Start causes")
struct NativeStartCauseTests {
    private func problem(_ reason: NativeStartCause.Reason, holds: Bool? = true, lines: [String] = [], exit: Int32? = nil) -> NativeStartProblem {
        var problem = NativeStartProblem(kind: .refused, lines: lines, cause: NativeStartCause(reason: reason, harness: "kestrel", model: "kestrel:openai/gpt-6"),
                                         holdsMessage: holds)
        problem.exitCode = exit
        return problem
    }

    @Test func signedOutSaysWhatIsKeptAndPutsSignInBeforeRetry() throws {
        let signedOut = problem(.signedOut)
        let said = try #require(signedOut.explained(host: "Studio"))
        #expect(said.title == "Couldn’t start: Kestrel isn’t signed in to OpenAI")
        #expect(said.message == "Nothing has run. Your message is saved here. Sign in, then retry, or choose another model.")
        #expect(signedOut.actions(canRestart: true, canLocateFolder: false) == [.signIn(.kestrel, provider: "OpenAI"), .retry, .chooseModel])
        #expect(signedOut.cause?.source(thinking: "medium", host: "Studio") == "Kestrel, gpt-6, Medium, on Studio")
        #expect(signedOut.cause?.listedModel == "kestrel:openai/gpt-6")
    }

    @Test(arguments: NativeStartCause.Reason.allCases)
    func everyCauseSaysSomethingAndOffersRetry(_ reason: NativeStartCause.Reason) {
        #expect(problem(reason).explained(host: "Studio")?.title.isEmpty == false)
        #expect(problem(reason).actions(canRestart: true, canLocateFolder: false).contains(.retry))
        #expect(problem(reason).actions(canRestart: false, canLocateFolder: false).isEmpty)
    }

    @Test func aMessageTheHostDoesNotHoldIsNotCalledSaved() throws {
        #expect(try #require(problem(.timedOut).explained(host: "Studio")).message.contains("Your message is saved here."))
        #expect(!(try #require(problem(.timedOut, holds: nil).explained(host: "Studio")).message.contains("saved")))
    }

    @Test func aBannerOffTheNetworkOffersNothing() throws {
        let banner = try #require(NativeStartBanner(problem: problem(.signedOut), restart: nil, offered: true, live: false, host: "Studio", engine: .kestrel))
        #expect(banner.actions.isEmpty && banner.title.hasPrefix("Couldn’t start"))
    }

    @Test func theCauseRoundTripsAndOneFromANewerHostIsIgnored() throws {
        for sent in [problem(.off), problem(.routeMismatch)] {
            #expect(try JSONDecoder().decode(NativeStartProblem.self, from: JSONEncoder().encode(sent)) == sent)
        }
        let newer = Data(#"{"kind":"refused","lines":["No."],"cause":{"reason":"moonPhase","harness":"kestrel"},"holdsMessage":true}"#.utf8)
        let read = try JSONDecoder().decode(NativeStartProblem.self, from: newer)
        #expect(read.cause == nil && read.kind == .refused && read.holdsMessage == true)
        let older = try JSONDecoder().decode(NativeStartProblem.self, from: Data(#"{"kind":"exited","lines":[]}"#.utf8))
        #expect(older.cause == nil && older.holdsMessage == nil)
    }
}
