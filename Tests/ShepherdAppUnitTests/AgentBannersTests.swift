import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSessions
import Testing
@testable import ShepherdApp

/// What the Mac's system notifications say (NotifCatalog, NotifMac): the title names the thread,
/// the subtitle is the kind, the body one sentence, the actions are the app's own choices for that
/// moment, and none shows while you're watching the agent.
@Suite("Agent banners")
struct AgentBannersTests {
    private let space = Fixture.space("s")

    private func agent(_ status: AgentStatus) -> Agent {
        var agent = Fixture.agent("Fix login", in: space).agent
        agent.status = status
        return agent
    }

    @Test @MainActor func aContinueBannerCarriesOnlyItsExactCheckpoint() throws {
        var snapshot = NativeThreadSnapshot(piSessionID: "session", generation: "generation", revision: 1,
            running: false, supportedActions: ["retry", "checkpointRecovery"], dialogsSupported: true, dialogs: [],
            messages: [NativeThreadMessage(entryID: "user", role: "user", blocks: [NativeThreadBlock(kind: .text, text: "original request")])],
            provisional: [], clipped: false)
        snapshot.checkpointRecovery = NativeCheckpointRecovery(version: 1,
            checkpoint: NativeRecoveryCheckpoint(token: "opaque-token", failedEntryID: "failed-entry"))
        let recovery = try #require(AgentBanners.recovery(in: snapshot))
        var banner = try #require(AgentBanners.status(of: agent(.done), from: .working,
            failure: TurnFailure(message: "FAKE failure"), watching: false))
        #expect(AgentNotifications.userInfo(banner)["recovery"] == nil, "old unbound notifications never recover a newer failure")
        #expect(banner.actions == [.open])
        banner.recovery = recovery
        #expect(banner.actions == [.retry, .open])
        #expect(banner.actions.map(\.title) == ["Continue", "Open"])
        #expect(BannerAction.reconnect.title == "Retry")
        let encoded = try #require(AgentNotifications.userInfo(banner)["recovery"])
        let decoded = try JSONDecoder().decode(NativeThreadRequest.self, from: Data(encoded.utf8))
        #expect(decoded == recovery)
        #expect(!encoded.contains("original request"))
        #expect(AgentBanners.matchesRecovery(decoded, in: snapshot))
        var changed = snapshot; changed.piSessionID = "new-session"
        #expect(!AgentBanners.matchesRecovery(decoded, in: changed))
        changed = snapshot; changed.generation = "new-generation"
        #expect(!AgentBanners.matchesRecovery(decoded, in: changed))
        changed = snapshot; changed.checkpointRecovery?.checkpoint?.token = "new-checkpoint"
        #expect(!AgentBanners.matchesRecovery(decoded, in: changed))
        changed = snapshot; changed.checkpointRecovery?.checkpoint?.failedEntryID = "different-failure"
        #expect(!AgentBanners.matchesRecovery(decoded, in: changed))
        changed = snapshot; changed.running = true
        #expect(AgentBanners.recovery(in: changed) == nil)
        #expect(!AgentBanners.matchesRecovery(decoded, in: changed))
        changed = snapshot; changed.checkpointRecovery?.refusal = "recovery_uncertain_tool"
        #expect(AgentBanners.recovery(in: changed) == nil)
        #expect(!AgentBanners.matchesRecovery(decoded, in: changed))
        changed = snapshot; changed.checkpointRecovery?.version = 2
        #expect(!AgentBanners.matchesRecovery(decoded, in: changed))
        changed = snapshot; changed.queue = NativeQueue(items: [.init(id: UUID(), text: "later", sentAt: 0)], paused: true)
        #expect(!AgentBanners.matchesRecovery(decoded, in: changed))
        changed = snapshot; changed.supportedActions = ["retry"]
        #expect(AgentBanners.recovery(in: changed) == nil)
        #expect(!AgentBanners.matchesRecovery(decoded, in: changed))
    }

    @Test(arguments: [
        (TurnFailure?.none, String?.some("Done. 3 files changed, tests pass."), "Turn finished",
         "Done. 3 files changed, tests pass.", [BannerAction.review], AgentBanner.Level.passive),
        (nil, nil, "Turn finished", "Finished its turn.", [.review], .passive),
        (TurnFailure(message: "Build failed in RemoteClient.swift."), nil, "Turn failed",
         "Build failed in RemoteClient.swift.", [.open], .active),
        (TurnFailure(message: nil), nil, "Turn failed", "The model request failed.", [.open], .active),
        (TurnFailure(message: "  \n"), nil, "Turn failed", "The model request failed.", [.open], .active),
    ])
    func aTurnEndingSaysWhatHappened(failure: TurnFailure?, result: String?, kind: String, body: String,
                                     actions: [BannerAction], level: AgentBanner.Level) throws {
        let agent = agent(.done)
        let banner = try #require(AgentBanners.status(of: agent, from: .working, failure: failure, result: result, watching: false))
        #expect(banner.title == "Fix login")
        #expect(banner.subtitle == kind)
        #expect(banner.body == body)
        #expect(banner.actions == actions)
        #expect(banner.level == level)
        // Successes are quiet; failures are not.
        #expect(banner.sound == (failure != nil))
        #expect(banner.target == .agent(agent.id))
        #expect(banner.group == "thread:\(agent.id.rawValue)")
        #expect(banner.identifier == "shepherd-status-\(agent.id.rawValue)")
    }

    @Test(arguments: ["working", "checking", "met", "paused", "needsYou"])
    func goalsDoNotAlsoPostIntermediateTurnFinishedBanners(_ state: String) {
        var agent = agent(.done)
        agent.goalState = state
        let banner = AgentBanners.status(of: agent, from: .working, failure: nil, watching: false)
        #expect((banner == nil) == (state == "working" || state == "checking"))
        if state != "working", state != "checking" { #expect(banner?.subtitle == "Turn finished") }
    }

    /// Launch resets, session restarts and a question are not a turn ending, and nothing posts
    /// while you're watching the agent.
    @Test(arguments: [
        (AgentStatus.idle, AgentStatus.done, false),
        (.done, .done, false),
        (.working, .idle, false),
        (.working, .working, false),
        (.working, .blocked, false),
        (.blocked, .working, false),
        (.working, .done, true),
    ])
    func onlyATurnEndingPosts(from old: AgentStatus, to status: AgentStatus, posts: Bool) {
        let failure = TurnFailure(message: "boom")
        #expect((AgentBanners.status(of: agent(status), from: old, failure: failure, watching: false) != nil) == posts)
        #expect(AgentBanners.status(of: agent(status), from: old, failure: failure, watching: true) == nil)
    }

    /// A long error shows its first line, cut short.
    @Test func aFailureQuotesTheFirstLineOfItsError() throws {
        let long = String(repeating: "x", count: 300)
        let banner = try #require(AgentBanners.status(of: agent(.done), from: .working,
                                                      failure: TurnFailure(message: "\(long)\nstack"), watching: false))
        #expect(banner.body.count == AgentBanners.quoteLimit)
        #expect(banner.body.hasSuffix("…"))
    }

    // MARK: The turn's result and its prompt

    private func message(_ role: String, _ text: String, status: String? = nil) -> NativeThreadMessage {
        NativeThreadMessage(entryID: UUID().uuidString, role: role, blocks: [NativeThreadBlock(kind: .text, text: text)],
                            status: status)
    }

    @Test(arguments: [
        ("**Done.** 3 files changed, tests pass.\n\nDetails follow.", "Done. 3 files changed, tests pass."),
        ("## Summary\n- Fixed `RemoteClient`", "Summary"),
        ("   ", nil),
    ])
    func theResultIsTheClosingReplysFirstLineWithoutMarkdown(reply: String, result: String?) {
        #expect(AgentBanners.result(reply) == result)
    }

    @Test func theClosingReplyIsTheLastAnswerAfterTheLastPrompt() {
        let messages = [message("user", "Fix it"), message("assistant", "Looking."), message("toolResult", "ok"),
                        message("assistant", "Done. Tests pass.")]
        #expect(AgentBanners.closingReply(in: messages) == "Done. Tests pass.")
        #expect(AgentBanners.closingReply(in: messages + [message("user", "And the docs?")]) == nil)
        #expect(AgentBanners.lastPrompt(in: messages) == "Fix it")
        #expect(AgentBanners.lastPrompt(in: messages + [message("user", "Later", status: "queued")]) == "Fix it",
                "a queued message has not opened a turn")
    }

    // MARK: Questions

    @Test func aSelectQuestionOffersItsOptions() {
        let agent = agent(.blocked)
        let dialog = NativeThreadDialog(id: "d1", kind: .select, title: "Which key joins a refund?", options: ["order_id", "payment_id"])
        let banner = AgentBanners.question(NativeQuestionPrompt(dialog: dialog), asked: "Which key joins a refund?",
                                           title: agent.name, target: .agent(agent.id), automation: false)
        #expect(banner.title == agent.name && banner.body == "Which key joins a refund?", "the thread and the question reach the notification")
        #expect(banner.actions == [.option(1, title: "order_id"), .option(2, title: "payment_id")])
        #expect(banner.question == "d1")
        #expect(banner.level == .active)
        #expect(banner.identifier == "shepherd-question-\(agent.id.rawValue)")
    }

    @Test(arguments: [
        (NativeThreadDialog.Kind.confirm, [BannerAction.option(1, title: "Yes"), .option(2, title: "No")]),
        (.input, [.reply(placeholder: "Type your answer…")]),
        (.editor, [.reply(placeholder: "Type your answer…")]),
    ])
    func eachKindOfQuestionOffersTheDocksChoices(kind: NativeThreadDialog.Kind, actions: [BannerAction]) {
        let prompt = NativeQuestionPrompt(dialog: NativeThreadDialog(id: "d", kind: kind, title: "Go on?"))
        #expect(AgentBanners.answers(prompt) == actions)
    }

    /// A question the dock can't answer (an external editor open) only opens the thread; one the
    /// thread couldn't be read for still says what it asks.
    @Test func aQuestionThatCannotBeAnsweredHereOnlyOpens() {
        let blocked = NativeQuestionPrompt(dialog: NativeThreadDialog(id: "d", kind: .input, title: "Name?", unavailable: "external-editor"))
        #expect(AgentBanners.answers(blocked) == [.open])
        let unread = AgentBanners.question(nil, asked: "Name?", title: "Triage", target: .agent(AgentID()), automation: true)
        #expect(unread.actions == [.open])
        #expect(unread.body == "Name?")
        #expect(unread.subtitle == "Automation question")
    }

    /// Agreeing to a hook is done in its thread, where its whole command shows.
    @Test @MainActor func aHooksConsentOnlyOpens() {
        let ask = NativeThreadDialog(id: "h", kind: .select, title: NativeHookAsk.title, options: [NativeHookAsk.deny, NativeHookAsk.allow])
        let banner = ThreadBanners.question([ask], asked: ask.title, title: "Triage", target: .agent(AgentID()), automation: false)
        #expect(banner.actions == [.open])
        // A card that can't be read, and a thread that couldn't be.
        let title = NativeHookProposal.marker + "\n{"
        let malformed = NativeThreadDialog(id: "h", kind: .select, title: title, options: [NativeHookProposal.addToMac, NativeHookProposal.notNow])
        for dialogs in [[malformed], []] {
            let banner = ThreadBanners.question(dialogs, asked: title, title: "Triage", target: .agent(AgentID()), automation: false)
            #expect(banner.actions == [.open] && banner.body == "A hook is waiting on you")
        }
    }

    @Test func aHostGoingAwaySaysSoWithRetry() {
        let id = UUID()
        let banner = AgentBanners.hostOffline(name: "orbit", hostID: id)
        #expect(banner.title.contains("orbit"), "it names the host")
        #expect(banner.actions == [.reconnect], "the one thing to do is reconnect")
        #expect(banner.group == "host:\(id.uuidString)")
    }

    /// A remote thread's banners are its host's: another host's thread with the same id is apart.
    @Test func aRemoteThreadsBannersCarryItsHost() {
        let agentID = AgentID()
        let one = BannerTarget.remote(RemoteAgentRef(hostID: UUID(), agentID: agentID))
        let other = BannerTarget.remote(RemoteAgentRef(hostID: UUID(), agentID: agentID))
        #expect(AgentBanners.identifier("question", one) != AgentBanners.identifier("question", other))
        #expect(AgentBanners.group(one) != AgentBanners.group(.agent(agentID)))
    }

    // MARK: Answering

    @Test func aResponseNamesItsActionAmongTheBannersActions() {
        let actions: [BannerAction] = [.option(1, title: "Yes"), .option(2, title: "No"), .reply(placeholder: "Reply…")]
        #expect(BannerAction.named("option.2", in: actions) == .option(2, title: "No"))
        #expect(BannerAction.named("reply", in: actions) == .reply(placeholder: "Reply…"))
        #expect(BannerAction.named("retry", in: actions) == nil)
        // Answering and retrying never bring Shepherd forward; Open and Review do.
        #expect(actions.allSatisfy { !$0.opensShepherd })
        #expect(BannerAction.open.opensShepherd && BannerAction.review.opensShepherd)
    }

    @Test func aBannersTargetComesBackFromItsUserInfo() {
        let agent = AgentID(), host = UUID()
        #expect(AgentNotifications.target(["agentID": agent.rawValue]) == .agent(agent))
        #expect(AgentNotifications.target(["agentID": agent.rawValue, "hostID": host.uuidString])
                == .remote(RemoteAgentRef(hostID: host, agentID: agent)))
        #expect(AgentNotifications.target(["hostID": host.uuidString]) == .host(host))
        #expect(AgentNotifications.target([:]) == nil)
    }

    /// A loop's banner carries its loop and what it is about, so a click opens the pick; each kind is its own banner.
    @Test func aClosedThreadsBannerSaysWhichBranchStayed() {
        let remote = "its branch on GitHub"
        let plain = AgentBanners.pullRequestClosed(agent(.done), number: 4, branch: "agent/fix", remote: remote)
        #expect(plain.body == "Deleted the thread, its worktree, agent/fix and its branch on GitHub.")
        let kept = AgentBanners.pullRequestClosed(agent(.done), number: 4, branch: "feat/next", remote: remote, keptBranch: "agent/fix")
        #expect(kept.body == "Deleted the thread, its worktree and its branch on GitHub. "
                + "Kept the local branch agent/fix: Shepherd found no other branch or remote holding all its commits.")
    }

    @Test @MainActor func aLoopsBannerCarriesItsLoopAndKind() {
        let loop = AutomationID()
        let pick = AgentBanners.automation(title: "Checkout latency", body: "Cycle 7 is waiting for your pick.", loop: loop, kind: .pick)
        let info = AgentNotifications.userInfo(pick)
        #expect(info["loopID"] == loop.rawValue && info["loopKind"] == "pick" && pick.subtitle == "Loop")
        let met = AgentBanners.automation(title: "Checkout latency", body: "Goal met.", loop: loop, kind: .goalMet)
        #expect(met.identifier != pick.identifier, "a goal met doesn't replace the pick waiting")
        let plain = AgentBanners.automation(title: "Watch CI", body: "The run couldn't start.")
        #expect(AgentNotifications.userInfo(plain)["loopID"] == nil && plain.subtitle == "Automation")
    }

    // MARK: Once per question

    @Test func eachThreadQuestionPostsOnceAndComesDownWhenAnswered() {
        var asks = ThreadAsks<AgentID>()
        let agent = AgentID()
        #expect(asks.update(agent, waitingOn: nil) == nil)
        #expect(asks.update(agent, waitingOn: "Keep the alias?") == .asked("Keep the alias?"))
        #expect(asks.update(agent, waitingOn: " Keep the alias? ") == nil, "the same question")
        #expect(asks.update(agent, waitingOn: "Which key?") == .asked("Which key?"))
        #expect(asks.current(agent) == "Which key?")
        #expect(asks.update(agent, waitingOn: "  ") == .answered)
        #expect(!asks.isAsking(agent))
        _ = asks.update(agent, waitingOn: "Again?")
        #expect(asks.prune { $0 == agent } == [agent])
        #expect(asks.update(agent, waitingOn: "Again?") == .asked("Again?"), "a deleted thread forgets")
    }
}
