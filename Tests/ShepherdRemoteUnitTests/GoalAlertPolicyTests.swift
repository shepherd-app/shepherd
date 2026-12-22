import Testing
import Foundation
import ShepherdProtocol
import ShepherdRemote

private func goal(id: String = "goal-1", state: NativeGoalState) -> NativeGoal {
    NativeGoal(id: id, text: "Tidy the shed", state: state)
}

@Suite("Goal alert predicate")
struct GoalAlertPolicyTests {
    @Test func availabilityDependsOnlyOnBundleAndAuthorization() {
        let available: (String?, Bool) -> Bool = GoalAlertPolicy.isAvailable
        #expect(available("com.bailycase.shepherd.ios", true))
        #expect(!available("com.bailycase.shepherd.ios", false))
        #expect(!available("com.shepherd.ios-fixture", true))
        #expect(!available(nil, true))
    }

    struct Transition: Sendable, CustomTestStringConvertible {
        let name: String
        let old: NativeGoal?
        let new: NativeGoal?
        let previouslyLive: Bool
        let live: Bool
        let pushEnabled: Bool
        let posts: Bool
        var testDescription: String { name }
    }

    @Test(arguments: [
        Transition(name: "met transition posts",
                   old: goal(state: .working), new: goal(state: .met), previouslyLive: true, live: true, pushEnabled: false, posts: true),
        Transition(name: "needs you transition posts",
                   old: goal(state: .checking), new: goal(state: .needsYou), previouslyLive: true, live: true, pushEnabled: false, posts: true),
        Transition(name: "first snapshot is a baseline, not an alert",
                   old: nil, new: goal(state: .met), previouslyLive: true, live: true, pushEnabled: false, posts: false),
        Transition(name: "reconnect does not replay an old alert",
                   old: goal(state: .working), new: goal(state: .met), previouslyLive: false, live: true, pushEnabled: false, posts: false),
        Transition(name: "same state revision is not an alert",
                   old: goal(state: .working), new: goal(state: .working), previouslyLive: true, live: true, pushEnabled: false, posts: false),
        Transition(name: "working to checking stays quiet",
                   old: goal(state: .working), new: goal(state: .checking), previouslyLive: true, live: true, pushEnabled: false, posts: false),
        Transition(name: "checking to working stays quiet",
                   old: goal(state: .checking), new: goal(state: .working), previouslyLive: true, live: true, pushEnabled: false, posts: false),
        Transition(name: "different goal is not a transition",
                   old: goal(id: "goal-1", state: .working), new: goal(id: "goal-2", state: .met), previouslyLive: true, live: true, pushEnabled: false, posts: false),
        Transition(name: "push enabled suppresses the local post",
                   old: goal(state: .working), new: goal(state: .met), previouslyLive: true, live: true, pushEnabled: true, posts: false),
        Transition(name: "disconnected thread stays quiet",
                   old: goal(state: .working), new: goal(state: .met), previouslyLive: true, live: false, pushEnabled: false, posts: false),
        Transition(name: "no goal stays quiet",
                   old: goal(state: .working), new: nil, previouslyLive: true, live: true, pushEnabled: false, posts: false),
    ])
    func postsOnlyForAFreshTerminalTransition(_ t: Transition) {
        #expect(GoalAlertPolicy.shouldPost(old: t.old, new: t.new, previouslyLive: t.previouslyLive,
                                           live: t.live, pushEnabled: t.pushEnabled) == t.posts, "\(t.name)")
    }
}
