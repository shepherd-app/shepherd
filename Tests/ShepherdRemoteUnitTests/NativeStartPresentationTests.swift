import Foundation
import Testing
import ShepherdProtocol
import ShepherdCore
@testable import ShepherdRemote

/// What the Can't start banner says for a pi that stopped, before it served and on its own after.
@Suite("Start problem copy")
struct NativeStartPresentationTests {
    @Test func startupExitUsesTheThreadsHarness() throws {
        let problem = NativeStartProblem(kind: .exited, exitCode: 69)
        let banner = try #require(NativeStartBanner(problem: problem, restart: nil, offered: true,
                                                   live: true, host: "orbit", engine: .muse))
        #expect(banner.title == "Muse Code exited while starting (code 69).")
        #expect(banner.actions == [.retry])
        #expect(problem.title(for: .kestrel) == "Kestrel exited while starting (code 69).")
        #expect(problem.title(for: nil) == "The agent exited while starting (code 69).")
    }

    @Test(arguments: [
        (NativeStartProblem(kind: .stopped, signal: 9), "The agent stopped unexpectedly (signal 9)."),
        (NativeStartProblem(kind: .stopped, exitCode: 1), "The agent stopped unexpectedly (code 1)."),
        (NativeStartProblem(kind: .stopped, exitCode: 0), "The agent stopped unexpectedly (code 0)."),
        (NativeStartProblem(kind: .stopped), "The agent stopped unexpectedly."),
    ])
    func aStoppedAgentSaysHowItEnded(_ problem: NativeStartProblem, _ title: String) {
        #expect(problem.title == title)
    }

    @Test func aStoppedAgentPointsAtRetryAndSaysTheConversationIsSaved() {
        let problem = NativeStartProblem(kind: .stopped, signal: 9, lines: ["FATAL ERROR: heap out of memory"])
        #expect(problem.advice() == "Retry to start it again. Its conversation is saved.")
        #expect(problem.advice(host: "orbit") == "Retry on orbit to start it again. Its conversation is saved.")
        #expect(problem.message(host: "orbit")
                == "Retry on orbit to start it again. Its conversation is saved.\n\nFATAL ERROR: heap out of memory")
    }

    @Test(arguments: [
        (NativeStartProblem(kind: .exited, exitCode: 1), "pi exited while starting (code 1)."),
        (NativeStartProblem(kind: .exited, signal: 9), "pi exited while starting (signal 9)."),
        (NativeStartProblem(kind: .exited), "pi exited while starting (signal)."),
    ])
    func aPiThatExitedWhileStartingShowsTheSignalNumberWhenKnown(_ problem: NativeStartProblem, _ title: String) {
        #expect(problem.title == title)
        #expect(problem.advice() == "Retry to start it again.")
    }

    @Test func everyKindHasATitleAndAdvice() {
        // A start the host refused says the host's own sentence, with no advice of this client's (below).
        for kind in NativeStartProblem.Kind.allCases where kind != .harnessMissing && kind != .refused {
            let problem = NativeStartProblem(kind: kind)
            #expect(!problem.title.isEmpty && !problem.advice().isEmpty && !problem.advice(host: "orbit").isEmpty)
        }
    }

    @Test(arguments: [(NativeStartProblem.Kind.harnessMissing, "Install it on orbit."), (.refused, "The thread runs on orbit.")])
    func aStartTheHostRefusedSaysTheHostsSentenceWhereItRunsAndOffersRetry(_ kind: NativeStartProblem.Kind, _ away: String) throws {
        let sentence = "Install Claude Code in Settings → Claude Code to resume this thread."
        let problem = NativeStartProblem(kind: kind, lines: [sentence])
        let banner = try #require(NativeStartBanner(problem: problem, restart: nil, offered: true, live: true, host: "orbit", engine: .claude))
        #expect(banner.title == sentence && banner.message == away && banner.actions == [.retry])
        // The Mac's own app needs no other Mac named.
        #expect(problem.message().isEmpty && problem.title == sentence)
        #expect(NativeStartProblem(kind: kind).title(for: .claude) == "Claude Code couldn't start.")
    }

    // MARK: Retry from a phone or tablet

    @Test func aPhoneWhoseHostTakesRestartRetriesInsteadOfSendingThePersonToTheHost() {
        let stopped = NativeStartProblem(kind: .stopped, signal: 9)
        #expect(stopped.advice(host: "orbit", retryHere: true) == "Retry to start it again. Its conversation is saved.")
        #expect(stopped.advice(host: "orbit", retryHere: false) == stopped.advice(host: "orbit"))
        #expect(stopped.advice(retryHere: false) == "Retry on the host to start it again. Its conversation is saved.")
        let signedOut = NativeStartProblem(kind: .notSignedIn)
        #expect(signedOut.advice(host: "orbit", retryHere: true) == "Sign in to a provider for Shepherd's pi (Settings ▸ Pi), then Retry.")
        #expect(signedOut.advice(host: "orbit") == "Sign in to a provider for Shepherd's pi (Settings ▸ Pi), then Retry on orbit.")
        #expect(signedOut.advice() == "Sign in to a provider for Shepherd's pi (Settings ▸ Pi), then Retry.")
    }

    /// pi's `Model "x" not found` (a provider an extension adds, missing or not signed in on that Mac) says which model and which Mac,
    /// not that pi can't reach any model.
    @Test func aModelPiDoesNotHaveIsNamedWithTheMacThatLacksIt() {
        let problem = NativeStartProblem(kind: .notSignedIn, exitCode: 1,
                                         lines: ["Error: Model \"muse/muse-ember-1.1\" not found. Use --list-models to see available models."])
        #expect(problem.missingModel == "muse/muse-ember-1.1")
        #expect(problem.title == "pi has no model muse/muse-ember-1.1.")
        #expect(problem.advice(host: "horizon") == "horizon has no muse models: that provider isn't installed or signed in there. "
                + "Sign in to it on horizon (Settings ▸ Pi), then Retry on horizon. Or start a new thread on another model.")
        #expect(problem.advice() == "Shepherd's pi has no muse models: that provider isn't installed or signed in. "
                + "Sign in to it (Settings ▸ Pi), then Retry. Or start a new thread on another model.")
        let banner = NativeStartBanner(problem: problem, restart: nil, offered: true, live: true, host: "horizon")
        #expect(banner?.title == "pi has no model muse/muse-ember-1.1.")
        #expect(banner?.message.hasPrefix("horizon has no muse models") == true)
        #expect(banner?.message.contains("Sign in to it on horizon (Settings ▸ Pi), then Retry. ") == true)
        // No model at all is still a sign-in.
        let none = NativeStartProblem(kind: .notSignedIn, lines: ["No models available."])
        #expect(none.missingModel == nil && none.title == "pi can't reach a model.")
    }

    @Test func aConversationItCouldNotFindOffersStartNewConversationBesideRetry() {
        let problem = NativeStartProblem(kind: .resumedAsNew)
        #expect(problem.actions(canRestart: true, canLocateFolder: true) == [.startNewConversation, .retry])
        #expect(problem.actions(canRestart: true, canLocateFolder: false) == [.startNewConversation, .retry])
        #expect(problem.actions(canRestart: false, canLocateFolder: false).isEmpty)
        let advice = "It would have started a new, empty one, so Shepherd stopped it. The conversation's file is untouched."
        #expect(problem.advice(host: "orbit", retryHere: true) == advice)
        #expect(problem.advice() == advice)
        #expect(problem.advice(host: "orbit") == advice + " Retry on orbit.")
    }

    @Test func aMissingConversationWithAHeldOpeningOffersOnlyRetry() {
        let held = HeldOpening(sessionID: SessionID(rawValue: "session"), operationID: UUID())
        let problem = NativeStartProblem(kind: .resumedAsNew, holdsMessage: true, heldOpening: held)
        #expect(problem.actions(canRestart: true, canLocateFolder: true) == [.retry])
        #expect(problem.actions(canRestart: true, canLocateFolder: false) == [.retry])
        #expect(problem.actions(canRestart: false, canLocateFolder: false).isEmpty)
    }

    @Test func aMissingFolderHasNoRetryOnAPhoneOnlyGuidanceForTheHost() {
        let problem = NativeStartProblem(kind: .folderMissing)
        #expect(problem.actions(canRestart: true, canLocateFolder: true) == [.locateFolder], "the Mac's Retry is Locate Folder…")
        #expect(problem.actions(canRestart: true, canLocateFolder: false).isEmpty)
        #expect(problem.actions(canRestart: false, canLocateFolder: false).isEmpty)
        #expect(problem.advice(host: "orbit", retryHere: true)
                == "It was moved, renamed or deleted. Locate Folder… moves this thread and its conversation to where it is now, on orbit.")
        #expect(problem.advice(host: "orbit", retryHere: true) == problem.advice(host: "orbit"))
    }

    @Test(arguments: NativeStartProblem.Kind.allCases.filter { $0 != .folderMissing && $0 != .resumedAsNew })
    func everyOtherProblemOffersRetryOnlyWhereTheClientCanRestart(_ kind: NativeStartProblem.Kind) {
        let problem = NativeStartProblem(kind: kind)
        #expect(problem.actions(canRestart: true, canLocateFolder: false) == [.retry])
        #expect(problem.actions(canRestart: true, canLocateFolder: true) == [.retry])
        #expect(problem.actions(canRestart: false, canLocateFolder: true).isEmpty)
    }

    @Test func aHostMustAdvertiseBothCapabilitiesBeforeRetryIsOffered() {
        let actions = RemoteProtocol.agentActionsCapability
        let restart = RemoteProtocol.agentRestartCapability
        #expect(NativeStartRestart.isOffered(by: [actions, restart]))
        #expect(NativeStartRestart.isOffered(by: RemoteProtocol.capabilities))
        #expect(!NativeStartRestart.isOffered(by: [actions]))
        #expect(!NativeStartRestart.isOffered(by: [restart]))
        #expect(!NativeStartRestart.isOffered(by: [String]()))
    }

    // MARK: The banner a phone draws

    private func banner(_ problem: NativeStartProblem?, restart: NativeStartRestartState? = nil, offered: Bool = true,
                        live: Bool = true) -> NativeStartBanner? {
        NativeStartBanner(problem: problem, restart: restart, offered: offered, live: live, host: "orbit")
    }

    @Test func noProblemAndNoRestartDrawsNothing() {
        #expect(banner(nil) == nil)
        #expect(banner(nil, restart: .failed("no")) == nil, "a refusal needs the problem it refused")
    }

    @Test func aConnectedHostThatTakesRestartOffersRetry() throws {
        let shown = try #require(banner(NativeStartProblem(kind: .stopped, signal: 9)))
        #expect(shown.actions == [.retry])
        #expect(shown.message == "Retry to start it again. Its conversation is saved.")
        #expect(!shown.inProgress)
    }

    @Test func aDroppedConnectionOffersNoRetryAndSendsThePersonToTheHost() throws {
        let shown = try #require(banner(NativeStartProblem(kind: .stopped, signal: 9), live: false))
        #expect(shown.actions.isEmpty)
        #expect(shown.message == "Retry on orbit to start it again. Its conversation is saved.")
        let again = try #require(banner(NativeStartProblem(kind: .resumedAsNew), live: false))
        #expect(again.actions.isEmpty && again.message.hasSuffix("Retry on orbit."))
    }

    @Test func aHostWithoutRestartOffersNoRetry() throws {
        let shown = try #require(banner(NativeStartProblem(kind: .stopped), offered: false))
        #expect(shown.actions.isEmpty)
        #expect(shown.message.hasPrefix("Retry on orbit"))
    }

    @Test func notSignedInOffersRetryOnAPhoneWhichCanSignTheHostIn() throws {
        let shown = try #require(banner(NativeStartProblem(kind: .notSignedIn)))
        #expect(shown.actions == [.retry])
        #expect(shown.message == "Sign in to a provider for Shepherd's pi (Settings ▸ Pi), then Retry.")
    }

    @Test func aMissingFolderHasOnlyGuidance() throws {
        let shown = try #require(banner(NativeStartProblem(kind: .folderMissing)))
        #expect(shown.actions.isEmpty)
        #expect(shown.message.hasSuffix("on orbit."))
    }

    @Test func aRestartInProgressReplacesTheButtonsWithProgressWithOrWithoutTheProblem() throws {
        for restart in [NativeStartRestartState.asking, .starting] {
            for problem in [NativeStartProblem(kind: .stopped, signal: 9), nil] {
                let shown = try #require(banner(problem, restart: restart))
                #expect(shown.inProgress && shown.actions.isEmpty)
            }
        }
    }

    @Test func aRefusalStaysBesideTheProblemAndRetryComesBack() throws {
        let shown = try #require(banner(NativeStartProblem(kind: .stopped, signal: 9), restart: .failed("Couldn’t start the agent: no")))
        #expect(shown.actions == [.retry] && !shown.inProgress)
        #expect(shown.message == "Retry to start it again. Its conversation is saved.\n\nCouldn’t start the agent: no")
    }
}

/// Retry sent from a phone: the problem stays while the host is asked, and a refusal stays beside it.
@Suite("Retry a stopped agent", .timeLimit(.minutes(1)))
@MainActor
struct NativeStartRestartTests {
    typealias F = Fixture

    private func stopped(_ problem: NativeStartProblem) async -> (NativeThreadStore, FakeHost, Task<Void, Never>) {
        var snapshot = F.snapshot(generation: "start-problem", actions: [], messages: [])
        snapshot.startProblem = problem
        let host = FakeHost(snapshot)
        let store = manualStore()
        return (store, host, await start(store, host))
    }

    private func shown(_ store: NativeThreadStore) -> NativeStartBanner? {
        NativeStartBanner(store: store, offered: true, connected: true, host: "orbit")
    }

    @Test func retrySendsRestartPiAndTheThreadReadsAsStartingUntilPiIsUp() async {
        let (store, host, task) = await stopped(NativeStartProblem(kind: .stopped, signal: 9))
        defer { task.cancel() }
        #expect(store.startProblem != nil)
        host.starting = true
        var sent: [RemoteAgentAction] = []
        await NativeStartRestart.perform(.retry, store: store, offered: true, connected: true) { sent.append($0) }
        #expect(sent == [.restartPi(newConversation: false)])
        #expect(store.startProblem == nil && store.starting)
        #expect(shown(store)?.inProgress == true, "a thread with its history cached still says it is restarting")
    }

    @Test func theProblemStaysWhileTheHostIsAsked() async {
        let (store, _, task) = await stopped(NativeStartProblem(kind: .stopped, signal: 9))
        defer { task.cancel() }
        var release: CheckedContinuation<Void, Never>?
        let asked = Task { @MainActor in
            await NativeStartRestart.perform(.retry, store: store, offered: true, connected: true) { _ in await withCheckedContinuation { release = $0 } }
        }
        await until { store.startRestart == .asking }
        #expect(store.startProblem?.kind == .stopped, "the banner that owns the progress is still there")
        #expect(shown(store)?.inProgress == true)
        release?.resume()
        await asked.value
    }

    @Test func aDelayedRefusalStaysVisibleBesideRetry() async {
        struct Refused: LocalizedError { var errorDescription: String? { "the host said no" } }
        let (store, _, task) = await stopped(NativeStartProblem(kind: .stopped, signal: 9))
        defer { task.cancel() }
        var release: CheckedContinuation<Void, Never>?
        let asked = Task { @MainActor in
            await NativeStartRestart.perform(.retry, store: store, offered: true, connected: true) { _ in
                await withCheckedContinuation { release = $0 }
                throw Refused()
            }
        }
        await until { store.startRestart == .asking }
        #expect(shown(store)?.inProgress == true)
        release?.resume()
        await asked.value
        let banner = shown(store)
        #expect(banner?.inProgress == false && banner?.actions == [.retry], "the host still says pi is stopped, so Retry is back")
        #expect(banner?.message.hasSuffix("Couldn’t start the agent: the host said no") == true)
        // The next Retry clears the old refusal while it asks.
        var again: CheckedContinuation<Void, Never>?
        let second = Task { @MainActor in
            await NativeStartRestart.perform(.retry, store: store, offered: true, connected: true) { _ in await withCheckedContinuation { again = $0 } }
        }
        await until { store.startRestart == .asking }
        #expect(shown(store)?.inProgress == true && shown(store)?.message.contains("host said no") == false)
        again?.resume()
        await second.value
    }

    @Test func aPiThatStopsAgainAfterTheHostAcceptedBringsTheProblemBack() async {
        let (store, host, task) = await stopped(NativeStartProblem(kind: .stopped, signal: 9))
        defer { task.cancel() }
        await NativeStartRestart.perform(.retry, store: store, offered: true, connected: true) { _ in }
        #expect(store.startProblem?.kind == .stopped && shown(store)?.inProgress == false, "the host still says stopped: not stuck on starting")
        host.starting = true
        await NativeStartRestart.perform(.retry, store: store, offered: true, connected: true) { _ in }
        #expect(shown(store)?.inProgress == true)
        host.starting = false
        await store.refresh(fresh: true)
        #expect(shown(store)?.inProgress == false && shown(store)?.actions == [.retry], "pi stopped again")
    }

    @Test func startNewConversationSendsRestartPiForANewOne() async {
        let (store, _, task) = await stopped(NativeStartProblem(kind: .resumedAsNew))
        defer { task.cancel() }
        var sent: [RemoteAgentAction] = []
        await NativeStartRestart.perform(.startNewConversation, store: store, offered: true, connected: true) { sent.append($0) }
        #expect(sent == [.restartPi(newConversation: true)])
        #expect(sent.first?.capability == RemoteProtocol.agentRestartCapability)
    }

    @Test(arguments: [NativeStartProblem.Kind.exited, .resumedAsNew])
    func retryCarriesTheReviewedHeldOpening(kind: NativeStartProblem.Kind) async {
        let held = HeldOpening(sessionID: SessionID(rawValue: "session"), operationID: UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!,
                               revision: UUID(uuidString: "00000000-0000-0000-0000-00000000000B")!, operations: [UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!], imageCounts: [0])
        let (store, _, task) = await stopped(NativeStartProblem(kind: kind, holdsMessage: true, heldOpening: held))
        defer { task.cancel() }
        var sent: [RemoteAgentAction] = []
        await NativeStartRestart.perform(.startNewConversation, store: store, offered: true, connected: true) { sent.append($0) }
        #expect(sent.isEmpty)
        await NativeStartRestart.perform(.retry, store: store, offered: true, connected: true) { sent.append($0) }
        #expect(sent == [.restartPi(newConversation: false, retry: held)])
    }

    @Test func retryCarriesTheReviewedModelChoice() async {
        let held = HeldOpening(sessionID: SessionID(rawValue: "session"), operationID: UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!,
                               revision: UUID(uuidString: "00000000-0000-0000-0000-00000000000B")!, operations: [UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!], imageCounts: [0])
        // A client that watched the thread keeps what it drew: the stopped card's model is
        // the live one it reviewed.
        let host = FakeHost(F.snapshot(generation: "g", actions: [], messages: [], model: "stub/model-a"))
        let store = manualStore()
        let task = await start(store, host)
        defer { task.cancel() }
        var stopped = F.snapshot(generation: "start-problem", actions: [], messages: [])
        stopped.startProblem = NativeStartProblem(kind: .exited, holdsMessage: true, heldOpening: held)
        host.snapshot = stopped
        await store.refresh()
        var sent: [RemoteAgentAction] = []
        await NativeStartRestart.perform(.retry, store: store, offered: true, connected: true) { sent.append($0) }
        #expect(sent == [.restartPi(newConversation: false, model: "stub/model-a", retry: held)])
    }

    @Test func useSendsAnotherHarnessPickAsSetModelForTheHostToStage() async {
        let held = HeldOpening(sessionID: SessionID(rawValue: "session"), operationID: UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!,
                               revision: UUID(uuidString: "00000000-0000-0000-0000-00000000000B")!, operations: [UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!], imageCounts: [0])
        let cause = NativeStartCause(reason: .exited, harness: "pi", model: "stub/model-a")
        let (store, _, task) = await stopped(NativeStartProblem(kind: .exited, cause: cause, holdsMessage: true, heldOpening: held))
        defer { task.cancel() }
        var sent: [RemoteAgentAction] = []
        var asked: [NativeThreadRequest] = []
        await NativeStartRestart.use("kestrel:fixture/fixture", on: .pi, store: store, offered: true, connected: true,
                                     send: { sent.append($0) },
                                     ask: { asked.append($0); return .accepted(operationID: UUID()) })
        #expect(sent.isEmpty)
        #expect(asked.count == 1)
        guard case .setModel(let expected, let generation, _, let model) = asked.first else { Issue.record("no setModel: \(asked)"); return }
        #expect(model == "kestrel:fixture/fixture")
        #expect(expected == "session" && generation == HeldOpening.cardGeneration, "the pick names the held attempt it reviewed")
    }

    @Test func useSendsSameHarnessPickAsRetryWithModelAndIdentity() async {
        let held = HeldOpening(sessionID: SessionID(rawValue: "session"), operationID: UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!,
                               revision: UUID(uuidString: "00000000-0000-0000-0000-00000000000B")!, operations: [UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!], imageCounts: [0])
        let cause = NativeStartCause(reason: .exited, harness: "pi", model: "stub/model-a")
        let (store, _, task) = await stopped(NativeStartProblem(kind: .exited, cause: cause, holdsMessage: true, heldOpening: held))
        defer { task.cancel() }
        var sent: [RemoteAgentAction] = []
        var asked: [NativeThreadRequest] = []
        await NativeStartRestart.use("openai/gpt-x", on: .pi, store: store, offered: true, connected: true,
                                     send: { sent.append($0) },
                                     ask: { asked.append($0); return .accepted(operationID: UUID()) })
        #expect(sent == [.restartPi(newConversation: false, model: "openai/gpt-x", retry: held)])
        #expect(asked.isEmpty)
    }

    @Test func locateFolderIsNotARestart() async {
        let (store, _, task) = await stopped(NativeStartProblem(kind: .folderMissing))
        defer { task.cancel() }
        await NativeStartRestart.perform(.locateFolder, store: store, offered: true, connected: true) { _ in Issue.record("nothing is sent") }
        #expect(store.startProblem?.kind == .folderMissing && store.startRestart == nil)
    }

    @Test func aSuspendedThreadOnAConnectedHostOffersNoRetryAndSendsNothing() async {
        let (store, _, task) = await stopped(NativeStartProblem(kind: .stopped, signal: 9))
        defer { task.cancel() }
        #expect(shown(store)?.actions == [.retry])
        store.suspend()
        #expect(store.startProblem != nil && !store.isLive, "a detached thread keeps its problem")
        #expect(shown(store)?.actions.isEmpty == true, "the buttons follow the same check the tap does")
        await NativeStartRestart.perform(.retry, store: store, offered: true, connected: true) { _ in Issue.record("nothing is sent") }
        #expect(store.startRestart == nil)
    }

    @Test func aHostThatDoesNotOfferRestartSendsNothing() async {
        let (store, _, task) = await stopped(NativeStartProblem(kind: .stopped, signal: 9))
        defer { task.cancel() }
        await NativeStartRestart.perform(.retry, store: store, offered: false, connected: true) { _ in Issue.record("nothing is sent") }
        await NativeStartRestart.perform(.retry, store: store, offered: true, connected: false) { _ in Issue.record("nothing is sent") }
        #expect(store.startRestart == nil)
    }

    @Test func detachingAfterTheHostAcceptedClearsStarting() async {
        let (store, host, task) = await stopped(NativeStartProblem(kind: .stopped, signal: 9))
        defer { task.cancel() }
        host.starting = true
        await NativeStartRestart.perform(.retry, store: store, offered: true, connected: true) { _ in }
        #expect(store.startRestart == .starting)
        store.suspend()
        #expect(store.startRestart == nil)
        #expect(NativeStartBanner(store: store, offered: true, connected: false, host: "orbit")?.inProgress != true,
                "an offline thread does not say it is starting")
    }

    /// A harness that had served and then died is not one that can't start.
    @Test(arguments: NativeStartProblem.Kind.allCases)
    func theThreadHeaderSaysStoppedOnlyForOneThatHadServed(kind: NativeStartProblem.Kind) {
        #expect(NativeStartProblem(kind: kind).statusLabel == (kind == .stopped ? "Stopped" : "Can't start"))
        let cause = NativeStartCause(reason: .timedOut, harness: "kestrel", model: "openai/gpt-6")
        #expect(NativeStartProblem(kind: kind, cause: cause).statusLabel == "Can't start", "it never served")
    }
}

/// A stopped thread the host starts again on a message (Claude Code's): the composer stays usable.
@Suite("Send to a stopped thread that resumes", .timeLimit(.minutes(1)))
@MainActor
struct NativeResumeOnSendTests {
    typealias F = Fixture

    @Test(arguments: [true, false])
    func aMessageGoesOnceAndTheThreadReadsAsStarting(resumes: Bool) async {
        var snapshot = F.snapshot(generation: "preview", actions: [], messages: [F.assistant("from the file", id: "a")])
        snapshot.preview = true
        snapshot.startProblem = NativeStartProblem(kind: .stopped, exitCode: 69, resumesOnSend: resumes ? true : nil)
        let host = FakeHost(snapshot)
        let store = manualStore()
        let task = await start(store, host)
        defer { task.cancel() }
        #expect(store.acceptsSend == resumes)
        guard resumes, store.acceptsSend else { return }
        host.acceptAll()
        store.draft = "go on"
        await store.send()
        let sends = host.actions.filter { if case .send = $0 { true } else { false } }
        #expect(sends.count == 1)
        #expect(store.startProblem == nil && store.starting && store.draft.isEmpty)
    }
}
