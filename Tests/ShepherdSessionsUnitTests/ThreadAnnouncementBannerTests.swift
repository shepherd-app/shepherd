import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestKit

@Suite("Watched thread announcements")
@MainActor
struct ThreadAnnouncementBannerTests {
    @Test(arguments: [true, false])
    func aWatchedTurnsEndIsSpokenAndAFinishedOneFollowsTheSetting(notifyOnTurnFinished: Bool) {
        var agent = Agent(name: "Fix login", spaceID: SpaceID(), tabID: TabID())
        agent.status = .done
        let posted = Locked<[AgentBanner]>([])
        let spoken = Locked<[ThreadAnnouncement]>([])
        var sink = ThreadBanners.Sink(post: { banner in posted.withValue { $0.append(banner) } }, remove: { _ in }, isWatching: { _ in true },
                                      notifyOnTurnFinished: { notifyOnTurnFinished })
        sink.announce = { value in spoken.withValue { $0.append(value) } }
        let banners = ThreadBanners(state: { ShepherdState() }, sink: sink,
                                    request: { _, _ in .failure(code: "x", message: "unused") })
        banners.status(agent, from: .working, failure: nil)
        #expect(spoken.current == (notifyOnTurnFinished ? [.turnFinished] : []))
        banners.status(agent, from: .working, failure: TurnFailure(message: "Interrupted"))
        #expect(spoken.current.last == .turnFailed, "a failure is spoken whatever the setting")
        #expect(posted.current.isEmpty)
    }

    /// A restart restores a goal's wait: the first look takes it as posted, and only a later stop asks.
    @Test func aGoalAlreadyWaitingAtTheFirstLookIsNoNewQuestion() {
        var agent = Agent(name: "Fix login", spaceID: SpaceID(), tabID: TabID())
        agent.status = .blocked
        agent.goalState = NativeGoalState.needsYou.rawValue
        agent.goalWaitingOn = "Goal needs you"
        agent.waitingOn = "Goal needs you"
        let state = Locked(ShepherdState(agents: [agent]))
        let spoken = Locked<[ThreadAnnouncement]>([])
        var sink = ThreadBanners.Sink(post: { _ in }, remove: { _ in }, isWatching: { _ in true }, notifyOnTurnFinished: { true })
        sink.announce = { value in spoken.withValue { $0.append(value) } }
        let banners = ThreadBanners(state: { state.current }, sink: sink, request: { _, _ in .failure(code: "x", message: "unused") })
        banners.questions()
        #expect(spoken.current.isEmpty)
        #expect(banners.asks.current(agent.id) == "Goal needs you")
        state.withValue { $0.agents[0].waitingOn = nil }
        banners.questions()
        state.withValue { $0.agents[0].waitingOn = "Goal needs you" }
        banners.questions()
        #expect(spoken.current == [.question("Goal needs you")])
    }
}
