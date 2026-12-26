import Foundation
import Testing
import ShepherdCore

/// The reliability preference Auto may give a paired Mac, from what this Mac's own links saw (`FleetReliability`).
@Suite("Fleet reliability")
struct FleetReliabilityTests {
    typealias Observation = FleetReliability.Observation

    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let hour: TimeInterval = 3600
    static let a = UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000001")!
    static let b = UUID(uuidString: "BBBBBBBB-0000-0000-0000-000000000002")!
    static let me = UUID(uuidString: "CCCCCCCC-0000-0000-0000-000000000003")!

    /// An observation of `host`, `ago` seconds before `now`.
    static func seen(_ kind: FleetReliability.Kind, _ host: UUID = a, ago: TimeInterval) -> Observation {
        Observation(hostID: host, kind: kind, at: now.addingTimeInterval(-ago))
    }

    static func preference(_ observations: [Observation], _ host: UUID = a) -> Double {
        FleetReliability.preference(for: host, in: observations, now: now)
    }

    // MARK: Neutral

    @Test func aMacWithNoHistoryIsNeutral() {
        #expect(Self.preference([]) == 1)
        #expect(Self.preference([Self.seen(.unreachable, Self.b, ago: 100 * Self.hour)]) == 1)
    }

    @Test func aMacAlwaysReachableIsNeutralAndNeverRaised() {
        #expect(Self.preference([Self.seen(.reachable, ago: 200 * Self.hour)]) == 1)
    }

    @Test func aLittleUnreachableTimeWithNoOtherHistoryChangesNothing() {
        // 30 minutes unreachable against the 6 hours every Mac is credited with: 6 / 6.5 is above the reliable share.
        #expect(Self.preference([Self.seen(.unreachable, ago: 0.5 * Self.hour)]) == 1)
    }

    @Test func aMostlyReachableMacIsAsGoodAsOneAlwaysReachable() {
        // Away 8 hours of 100: well above 90%.
        let observations = [Self.seen(.reachable, ago: 100 * Self.hour), Self.seen(.unreachable, ago: 50 * Self.hour), Self.seen(.reachable, ago: 42 * Self.hour)]
        #expect(Self.preference(observations) == 1)
    }

    // MARK: What isn't the peer's doing

    @Test func timeThisMacWasNotWatchingCountsForNothing() {
        // Up an hour, then this Mac slept for four days and found the link dead for a moment on waking.
        let observations = [
            Self.seen(.reachable, ago: 100 * Self.hour), Self.seen(.unobserved, ago: 99 * Self.hour),
            Self.seen(.unreachable, ago: 3 * Self.hour + 30), Self.seen(.reachable, ago: 3 * Self.hour),
        ]
        let standing = FleetReliability.standing(of: Self.a, in: observations, now: Self.now)
        #expect(standing == FleetReliability.Standing(reachable: 4 * Self.hour, unreachable: 0))
        #expect(standing.preference == 1)
    }

    @Test func aDropShorterThanTheBlipIsNotHeldAgainstThePeerHoweverOften() {
        var observations = [Self.seen(.reachable, ago: 100 * Self.hour)]
        for drop in 1...90 {
            observations.append(Self.seen(.unreachable, ago: Double(100 - drop) * Self.hour))
            observations.append(Self.seen(.reachable, ago: Double(100 - drop) * Self.hour - 119))
        }
        #expect(FleetReliability.standing(of: Self.a, in: observations, now: Self.now).unreachable == 0)
        #expect(Self.preference(observations) == 1)
    }

    @Test func aDropThatHasOnlyJustBegunIsNotCountedYet() {
        let observations = [Self.seen(.reachable, ago: 10 * Self.hour), Self.seen(.unreachable, ago: 60)]
        #expect(FleetReliability.standing(of: Self.a, in: observations, now: Self.now).unreachable == 0)
    }

    @Test func unreachableTimeStopsCountingWhenThisMacStopsWatching() {
        let observations = [Self.seen(.unreachable, ago: 50 * Self.hour), Self.seen(.unobserved, ago: 48 * Self.hour)]
        #expect(FleetReliability.standing(of: Self.a, in: observations, now: Self.now) == FleetReliability.Standing(reachable: 0, unreachable: 2 * Self.hour))
    }

    // MARK: The preference

    @Test func anUnreliableMacIsPreferredLessInLineWithItsAvailability() {
        // Reachable 30 hours, away 64: (30 + 6) / 100 = 0.36 available; 0.85 + 0.15 * 0.36 / 0.9 = 0.91.
        let observations = [Self.seen(.reachable, ago: 94 * Self.hour), Self.seen(.unreachable, ago: 64 * Self.hour)]
        let standing = FleetReliability.standing(of: Self.a, in: observations, now: Self.now)
        #expect(standing == FleetReliability.Standing(reachable: 30 * Self.hour, unreachable: 64 * Self.hour))
        #expect(abs(standing.availability - 0.36) < 1e-9)
        #expect(abs(standing.preference - 0.91) < 1e-9)
    }

    @Test func thePreferenceNeverLeavesItsBounds() {
        let never = [Self.seen(.unreachable, ago: 1000 * Self.hour)]
        let worst = Self.preference(never)
        #expect(worst >= FleetReliability.floor && worst < FleetReliability.floor + 0.01)
        for standing in [FleetReliability.Standing(reachable: -5, unreachable: -5), .init(reachable: .infinity, unreachable: .infinity),
                         .init(reachable: 0, unreachable: .greatestFiniteMagnitude), .init(reachable: .nan, unreachable: 1)] {
            #expect((FleetReliability.floor...1).contains(standing.preference))
        }
    }

    @Test func onlyTheWindowCounts() {
        // Away for a week that ended eight days ago, reachable since: none of the absence is inside the last seven days.
        let observations = [Self.seen(.unreachable, ago: 15 * 24 * Self.hour), Self.seen(.reachable, ago: 8 * 24 * Self.hour)]
        #expect(FleetReliability.standing(of: Self.a, in: observations, now: Self.now) == FleetReliability.Standing(reachable: FleetReliability.window, unreachable: 0))
        // An absence that began before the window counts for the part inside it.
        let away = FleetReliability.standing(of: Self.a, in: [Self.seen(.unreachable, ago: 15 * 24 * Self.hour)], now: Self.now)
        #expect(away.unreachable == FleetReliability.window)
    }

    @Test func observationsFromTheFutureAndAClockSetBackAreHarmless() {
        // The last observation is stamped after now: passed over. The middle one is stamped before the one it follows: no length.
        let observations = [
            Self.seen(.reachable, ago: 10 * Self.hour), Self.seen(.unreachable, ago: 12 * Self.hour), Self.seen(.reachable, ago: 5 * Self.hour),
            Self.seen(.unreachable, ago: -Self.hour),
        ]
        #expect(FleetReliability.standing(of: Self.a, in: observations, now: Self.now) == FleetReliability.Standing(reachable: 5 * Self.hour, unreachable: 7 * Self.hour))
    }

    @Test func theSameObservationsAndClockAlwaysGiveTheSameAnswer() {
        let observations = [Self.seen(.reachable, ago: 94 * Self.hour), Self.seen(.unreachable, Self.b, ago: 70 * Self.hour), Self.seen(.unreachable, ago: 64 * Self.hour)]
        #expect(Self.preference(observations) == Self.preference(observations))
        #expect(Self.preference(observations, Self.b) == Self.preference(observations, Self.b))
    }

    // MARK: With the room rules

    /// `a` has been away most of the week; `b` has not.
    static let flaky = [seen(.reachable, ago: 94 * hour), seen(.unreachable, ago: 64 * hour), seen(.reachable, ago: hour), seen(.reachable, b, ago: 94 * hour)]

    static func winner(_ scores: [(UUID, Double)], local: UUID? = me, observations: [Observation] = flaky) -> UUID? {
        let candidates = scores.map { FleetRoom.Candidate(id: $0.0, score: $0.1) }
        return FleetRoom.nextGoesTo(FleetReliability.prefer(candidates, local: local, observations: observations, now: now), local: local)
    }

    @Test func ofTwoPeersWithAboutTheSameRoomTheReliableOneWins() {
        #expect(FleetRoom.nextGoesTo([.init(id: Self.a, score: 10), .init(id: Self.b, score: 9.5)], local: nil) == Self.a)
        #expect(Self.winner([(Self.a, 10), (Self.b, 9.5)], local: nil) == Self.b)
    }

    @Test func aPeerWithClearlyMoreRoomStillWinsHoweverUnreliable() {
        let never = [Self.seen(.unreachable, ago: 1000 * Self.hour), Self.seen(.reachable, Self.b, ago: 1000 * Self.hour)]
        #expect(Self.winner([(Self.a, 12), (Self.b, 10)], local: nil, observations: never) == Self.a)
    }

    @Test func withNoHistoryThePickIsWhatItWas() {
        let candidates = [FleetRoom.Candidate(id: Self.me, score: 4), .init(id: Self.a, score: 10), .init(id: Self.b, score: 9.5)]
        #expect(FleetReliability.prefer(candidates, local: Self.me, observations: [], now: Self.now) == candidates)
    }

    @Test func thisMacIsNeverScoredAndTheMoveMarginOnlyGetsHarderToClear() {
        // Observations filed under this Mac's own id change nothing of its score.
        let mine = [Self.seen(.unreachable, Self.me, ago: 100 * Self.hour)]
        #expect(FleetReliability.prefer([.init(id: Self.me, score: 4)], local: Self.me, observations: mine, now: Self.now) == [.init(id: Self.me, score: 4)])
        // 6.2 clears 1.5 x 4 for a reliable peer; the same room on the flaky one (x 0.91 or so) doesn't, and the work stays.
        #expect(Self.winner([(Self.me, 4), (Self.b, 6.2)]) == Self.b)
        #expect(Self.winner([(Self.me, 4), (Self.a, 6.2)]) == Self.me)
        // No score is ever raised, so nothing leaves this Mac that wouldn't have.
        for candidate in FleetReliability.prefer([.init(id: Self.a, score: 6.2), .init(id: Self.b, score: 6.2)], local: Self.me, observations: Self.flaky, now: Self.now) {
            #expect(candidate.score <= 6.2)
        }
    }

    @Test func aMacAutoNeverPicksStaysUnpicked() {
        // Manual only, stale and over the ceiling all score zero before the preference: zero times anything is zero.
        #expect(Self.winner([(Self.a, 0), (Self.b, 0)], local: nil) == nil)
        #expect(Self.winner([(Self.b, 0), (Self.a, 3)], local: nil) == Self.a)
    }

    // MARK: History

    @Test func theHistoryKeepsWhatChangedOnceAndInOrder() {
        var history = FleetReliability.History()
        history.record(.reachable, of: Self.a, at: Self.now.addingTimeInterval(-10 * Self.hour))
        history.record(.reachable, of: Self.a, at: Self.now.addingTimeInterval(-9 * Self.hour))
        history.record(.unreachable, of: Self.a, at: Self.now.addingTimeInterval(-4 * Self.hour))
        // A clock set back: stamped no earlier than the one it follows.
        history.record(.reachable, of: Self.a, at: Self.now.addingTimeInterval(-6 * Self.hour))
        #expect(history.observations.map(\.kind) == [.reachable, .unreachable, .reachable])
        #expect(history.observations.map(\.at) == history.observations.map(\.at).sorted())
        #expect(history.standing(of: Self.a, now: Self.now) == FleetReliability.Standing(reachable: 10 * Self.hour, unreachable: 0))
    }

    @Test func stoppingTheWatchClosesEveryMacWithoutBlame() {
        var history = FleetReliability.History()
        history.record(.reachable, of: Self.a, at: Self.now.addingTimeInterval(-10 * Self.hour))
        history.record(.unreachable, of: Self.b, at: Self.now.addingTimeInterval(-10 * Self.hour))
        history.stopWatching(at: Self.now.addingTimeInterval(-9 * Self.hour))
        history.stopWatching(at: Self.now.addingTimeInterval(-8 * Self.hour))
        #expect(history.observations.count == 4)
        #expect(history.standing(of: Self.a, now: Self.now) == FleetReliability.Standing(reachable: Self.hour, unreachable: 0))
        #expect(history.standing(of: Self.b, now: Self.now) == FleetReliability.Standing(reachable: 0, unreachable: Self.hour))
    }

    @Test func pruningKeepsWhatTheWindowNeedsAndChangesNoAnswer() {
        var observations: [Observation] = []
        for step in 0..<40 { observations.append(Self.seen(step.isMultiple(of: 2) ? .reachable : .unreachable, ago: Double(40 - step) * 12 * Self.hour)) }
        observations.append(Self.seen(.reachable, Self.b, ago: 30 * 24 * Self.hour))
        var history = FleetReliability.History(observations: observations)
        history.prune(now: Self.now)
        // 14 changes inside the seven days, the one that was in force as they opened, and the other Mac's only one.
        #expect(history.observations.count == 16)
        #expect(history.standing(of: Self.a, now: Self.now) == FleetReliability.standing(of: Self.a, in: observations, now: Self.now))
        #expect(history.standing(of: Self.b, now: Self.now).reachable == FleetReliability.window)
    }

    @Test func theHistoryIsBoundedAndForgetsAMacThatLeft() {
        var history = FleetReliability.History()
        for step in 0..<(FleetReliability.historyLimit + 500) {
            history.record(step.isMultiple(of: 2) ? .reachable : .unreachable, of: Self.a, at: Self.now.addingTimeInterval(Double(step)))
        }
        #expect(history.observations.count == FleetReliability.historyLimit)
        history.record(.reachable, of: Self.b, at: Self.now.addingTimeInterval(5000))
        history.forget(Self.a)
        #expect(history.observations.map(\.hostID) == [Self.b])
    }

    @Test func theHistoryRoundTripsAndHoldsOnlyAnIdAWordAndATime() throws {
        var history = FleetReliability.History()
        history.record(.reachable, of: Self.a, at: Self.now.addingTimeInterval(-10 * Self.hour))
        history.record(.unobserved, of: Self.a, at: Self.now.addingTimeInterval(-9 * Self.hour))
        let data = try JSONEncoder().encode(history)
        #expect(try JSONDecoder().decode(FleetReliability.History.self, from: data) == history)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let first = try #require((object["observations"] as? [[String: Any]])?.first)
        #expect(Set(first.keys) == ["hostID", "kind", "at"])
        // A history written before the field existed reads as empty.
        #expect(try JSONDecoder().decode(FleetReliability.History.self, from: Data("{}".utf8)).observations.isEmpty)
    }
}
