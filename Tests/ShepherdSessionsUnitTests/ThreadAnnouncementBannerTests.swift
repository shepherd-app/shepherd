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
}
