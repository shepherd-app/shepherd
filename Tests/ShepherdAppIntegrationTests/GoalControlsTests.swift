import AppKit
import Foundation
import ShepherdProtocol
import ShepherdRemote
import ShepherdTestSupport
import ShepherdUI
import ShepherdViews
import SwiftUI
import Testing
@testable import ShepherdApp

/// The real goal chip over a ThreadView and the panel it opens, sharing one store. AX attachment and
/// text scaling are process-wide, so every scenario runs in an exit child; windows never become key
/// and no events are posted.
@Suite("Goal controls", .integrationTimeLimit)
struct GoalControlsTests {
    @Test func everyStateShowsItsChipAndThePanelOffersOnlyItsActionsAndTheyReachTheHost() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.controlsByState() }
        }
    }

    @Test func aPendingQuestionDisablesResumeUntilTheQuestionIsAnswered() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.answerThenResume() }
        }
    }

    @Test func pauseStillWorksDuringAWorkerTurn() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.duringWork() }
        }
    }

    @Test func aStaleGoalFenceIsRefusedAndTheNextPressUsesTheRefreshedFence() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.staleFence() }
        }
    }

    @Test func aGoalStopKeepsItsDiagnosticHiddenUntilItsDisclosureIsPressed() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.disclosure() }
        }
    }

    @MainActor
    private static func disclosure() async throws {
        AccessibilityNode.enable()
        let window = OffscreenWindow(dark: true)
        defer { window.close() }
        window.show(GoalRecordLine(text: "Goal needs you · choose a deployment target\n\nDetails:\nChoose staging or production. Diagnostic entry-7f9a4d.")
            .padding(SH.Space.l).frame(width: 640, height: 240, alignment: .top))
        try await eventuallyOnMain("the Details disclosure to attach") { window.element("Details") != nil }
        #expect(!window.elements().contains { (($0.label ?? "") + ($0.value ?? "")).contains("entry-7f9a4d") })
        try window.press("Details", role: #require(window.element("Details")?.role))
        try await eventuallyOnMain("the proof to appear after its disclosure is pressed") {
            window.elements().contains { (($0.label ?? "") + ($0.value ?? "")).contains("entry-7f9a4d") }
        }
        #expect(!window.window.isKeyWindow)
    }

    /// The panel's actions by the chip's state; a resting goal is Working with a wake time.
    private static let states: [(NativeGoal, String, [String])] = [
        (goal(.ready, text: ""), "Goal, Ready", ["Turn off"]),
        (goal(.working), "Goal, Working, 6m 40s", ["Pause", "Turn off"]),
        (resting(), "Goal, Resting", ["Pause", "Turn off", "Wake now"]),
        (goal(.checking), "Goal, Checking, 6m 40s", ["Pause", "Turn off"]),
        (goal(.met), "Goal, Met, 6m 40s", ["Turn off"]),
        (goal(.paused), "Goal, Paused, 6m 40s", ["Turn off", "Resume"]),
        (goal(.needsYou), "Goal, Needs you", ["Turn off", "Resume"]),
    ]

    private static func resting() -> NativeGoal {
        var value = goal(.working)
        value.restingUntil = (Date().timeIntervalSince1970 + 12 * 60) * 1000
        value.waitingFor = "CI on #482"
        return value
    }

    private static func goal(_ state: NativeGoalState, revision: Int = 4, text: String = "Ledger tests pass and go vet is clean.") -> NativeGoal {
        NativeGoal(id: "00000000-0000-0000-0000-0000000000AA", revision: revision, text: text, state: state,
                   elapsedSeconds: 400, tokensUsed: 71_000,
                   reason: state == .needsYou ? "The agent is waiting for your answer." : "Keep this stop/check reason.")
    }

    @MainActor
    private final class Host {
        let store = NativeThreadStore()
        let commands = ThreadCommandCenter()
        let window: OffscreenWindow
        /// The chip's popover content, drawn on its own: a popover never opens without a click.
        let panel: OffscreenWindow
        var snapshot: NativeThreadSnapshot
        var requests: [NativeThreadRequest] = []
        var goalRequests: [NativeThreadRequest] {
            requests.filter { if case .goal = $0 { true } else { false } }
        }
        static let actions: Set<String> = ["Pause", "Resume", "Wake now", "Turn off"]
        var buttons: [String] {
            panel.elements().filter { $0.role == "AXButton" }.compactMap(\.label).filter { Self.actions.contains($0) }
        }
        var chip: String? {
            window.elements().first { $0.role == "AXButton" && ($0.label ?? "").hasPrefix("Goal, ") }?.label
        }

        init(goal: NativeGoal?, running: Bool = false, dialogs: [NativeThreadDialog] = []) {
            snapshot = ComposerThread.snapshot(messages: 6, commands: [], dialogs: dialogs)
            snapshot.goal = goal
            snapshot.running = running
            // This snapshot-only host opts in to goals; no AppSettings or SessionServer is involved.
            snapshot.supportedActions.append("goal")
            window = OffscreenWindow(dark: true)
            panel = OffscreenWindow(dark: true)
            let request: NativeThreadStore.Request = { [weak self] value in
                guard let self else { return .failure(code: "gone", message: "Host released") }
                self.requests.append(value)
                switch value {
                case .goal(let session, let generation, let operation, let action, let expectedID, let expectedRevision, let expectedState):
                    guard session == self.snapshot.piSessionID, generation == self.snapshot.generation,
                          var current = self.snapshot.goal else {
                        return .failure(code: "stale_session", message: "The session changed.")
                    }
                    guard expectedID == current.id, expectedRevision == current.revision, expectedState == current.state else {
                        return .failure(code: "stale_goal", message: "The goal changed. Refresh it before acting.")
                    }
                    // Mirror shepherd-goal: edit changes the condition, not the state/reason;
                    // an unchanged condition is accepted without invalidating the revision.
                    switch action {
                    case .pause: current.state = .paused; current.reason = "Paused by you."
                    case .resume:
                        guard self.snapshot.dialogs.isEmpty else {
                            return .failure(code: "question_pending", message: "Answer the question before resuming the goal.")
                        }
                        // On a resting goal Resume is Wake now: it stays Working, without the wake time.
                        current.state = .working; current.reason = nil; current.restingUntil = nil; current.waitingFor = nil
                    case .clear:
                        self.snapshot.goal = nil
                        self.snapshot.revision += 1
                        return .accepted(operationID: operation)
                    case .confirm:
                        guard current.state == .needsYou, current.confirmationRequired == true, self.snapshot.dialogs.isEmpty else {
                            return .failure(code: "invalid", message: "Confirmation unavailable.")
                        }
                        current.state = .met
                        current.confirmationRequired = false
                        current.confirmedByUser = true
                    case .edit(let text):
                        guard action.isValid else { return .failure(code: "invalid", message: "Invalid goal edit.") }
                        if text == current.text { return .accepted(operationID: operation) }
                        current.text = text
                    case .set: return .failure(code: "invalid", message: "This fixture edits existing goals only.")
                    }
                    current.revision += 1
                    self.snapshot.goal = current
                    self.snapshot.revision += 1
                    return .accepted(operationID: operation)
                case .answer(let session, let generation, let operation, let dialogID, _):
                    guard session == self.snapshot.piSessionID, generation == self.snapshot.generation,
                          self.snapshot.dialogs.contains(where: { $0.id == dialogID }) else {
                        return .failure(code: "stale_dialog", message: "The question changed.")
                    }
                    self.snapshot.dialogs.removeAll { $0.id == dialogID }
                    if self.snapshot.goal?.state == .needsYou {
                        self.snapshot.goal?.reason = "Answer received; resume to continue the goal."
                    }
                    self.snapshot.revision += 1
                    return .accepted(operationID: operation)
                default: return .snapshot(value: self.snapshot)
                }
            }
            window.show(ThreadView(store: store, active: true, isFocused: false, request: request,
                                   commandKey: "goal-controls", listModels: { .empty })
                .environment(\.threadCommands, commands)
                .environment(\.shMotionPaused, true)
                .environment(\._accessibilityReduceMotion, true)
                .transaction { $0.disablesAnimations = true })
            panel.show(ThreadGoalPanel(store: store, active: true)
                .environment(\.shMotionPaused, true)
                .transaction { $0.disablesAnimations = true })
        }

        func ready() async throws {
            try await eventuallyOnMain("the goal thread to load its chip and panel") {
                store.ready && store.goal == snapshot.goal && Set(buttons) == Set(snapshot.goal.map { goal in
                    GoalControlsTests.states.first { $0.0.state == goal.state && $0.0.isResting == goal.isResting }!.2
                } ?? [])
            }
            #expect(!window.window.isKeyWindow && !panel.window.isKeyWindow, "the fixture never takes the user's focus")
        }

        func button(_ label: String) -> AccessibilityNode? {
            panel.elements().first { $0.role == "AXButton" && $0.label == label }
        }

        func press(_ label: String) throws {
            let found = try #require(button(label), "\(label) exists")
            try #require(found.goalIsEnabled, "\(label) is enabled")
            try panel.press(label)
        }

        func expectRequest(_ action: NativeGoalAction, fencedBy goal: NativeGoal, index: Int = 0) throws {
            try #require(goalRequests.indices.contains(index))
            guard case .goal(let session, let generation, _, let sent, let id, let revision, let state) = goalRequests[index] else {
                Issue.record("Missing goal request"); return
            }
            #expect(session == snapshot.piSessionID && generation == snapshot.generation)
            #expect(sent == action && id == goal.id && revision == goal.revision && state == goal.state)
        }

        func close() { store.stop(); window.close(); panel.close() }
    }

    @MainActor
    private static func controlsByState() async throws {
        AccessibilityNode.enable()
        for (original, chip, offered) in states {
            for label in offered {
                let host = Host(goal: original)
                defer { host.close() }
                try await host.ready()
                #expect(host.chip?.hasPrefix(chip) == true, "\(chip) reads as its state: \(host.chip ?? "none")")
                #expect(Set(host.buttons) == Set(offered), "\(chip) offers no other state's actions")
                try host.press(label)
                try await eventuallyOnMain("\(chip) \(label) to reach the host") { host.goalRequests.count == 1 && !host.store.busy }
                switch label {
                case "Pause", "Resume", "Wake now":
                    let pausing = label == "Pause"
                    try host.expectRequest(pausing ? .pause : .resume, fencedBy: original)
                    var expected = original
                    expected.state = pausing ? .paused : .working
                    expected.reason = pausing ? "Paused by you." : nil
                    if !pausing { expected.restingUntil = nil; expected.waitingFor = nil }
                    expected.revision += 1
                    try await eventuallyOnMain("the chip and panel to show the resulting goal") {
                        host.store.goal == expected && Set(host.buttons) == Set(pausing ? ["Turn off", "Resume"] : ["Pause", "Turn off"])
                    }
                case "Turn off":
                    try host.expectRequest(.clear, fencedBy: original)
                    try await eventuallyOnMain("Turn off to remove the chip and every action") {
                        host.store.goal == nil && host.buttons.isEmpty && host.chip == nil
                    }
                default: Issue.record("Unexpected action \(label)")
                }
            }
        }
        let empty = Host(goal: nil)
        defer { empty.close() }
        try await empty.ready()
        #expect(empty.buttons.isEmpty && empty.chip == nil)
    }

    @MainActor
    private static func answerThenResume() async throws {
        AccessibilityNode.enable()
        for state in [NativeGoalState.paused, .needsYou] {
            let question = NativeThreadDialog(id: "permission", kind: .confirm, title: "Run the race checks?")
            let host = Host(goal: goal(state), dialogs: [question])
            defer { host.close() }
            try await host.ready()
            try await eventuallyOnMain("the question to appear with disabled Resume") {
                host.store.dialogs.count == 1 && host.button("Resume")?.goalIsEnabled == false
                    && host.window.elements().contains { $0.role == "AXButton" && $0.label == "Yes" }
            }
            let original = try #require(host.store.goal)
            _ = host.button("Resume")?.press()
            try host.window.press("Yes")
            try await eventuallyOnMain("the answer to resolve the question and enable Resume") {
                host.store.dialogs.isEmpty && !host.store.busy && host.button("Resume")?.goalIsEnabled == true
            }
            #expect(host.goalRequests.isEmpty, "a disabled Resume sends no request or automatic continuation")
            #expect(host.store.goal?.state == state)
            let answered = host.requests.compactMap { request -> NativeDialogAnswer? in
                guard case .answer(let session, let generation, _, let id, let answer) = request else { return nil }
                #expect(session == host.snapshot.piSessionID && generation == host.snapshot.generation && id == question.id)
                return answer
            }
            #expect(answered == [.confirm(value: true)])
            let displayed = try #require(host.store.goal)
            #expect(displayed.id == original.id && displayed.revision == original.revision)
            try host.press("Resume")
            try await eventuallyOnMain("Resume after the answer to start work") { host.store.goal?.state == .working && !host.store.busy }
            #expect(host.goalRequests.count == 1)
            try host.expectRequest(.resume, fencedBy: displayed)
            #expect(host.store.goal?.reason == nil && host.store.goal?.revision == displayed.revision + 1)
        }
    }

    @MainActor
    private static func duringWork() async throws {
        AccessibilityNode.enable()
        for state in [NativeGoalState.working, .checking] {
            let original = goal(state)
            let host = Host(goal: original, running: true)
            defer { host.close() }
            try await host.ready()
            try host.press("Pause")
            try await eventuallyOnMain("Pause while pi runs to stop only the goal") { host.store.goal?.state == .paused && !host.store.busy }
            try host.expectRequest(.pause, fencedBy: original)
            #expect(host.store.snapshot?.running == true)
            #expect(!host.requests.contains { if case .abort = $0 { true } else { false } })
        }
    }

    @MainActor
    private static func staleFence() async throws {
        AccessibilityNode.enable()
        let original = goal(.working)
        let host = Host(goal: original)
        defer { host.close() }
        try await host.ready()
        let newer = goal(.working, revision: original.revision + 1, text: "Edited elsewhere.")
        host.snapshot.goal = newer
        host.snapshot.revision += 1
        try host.press("Pause")
        try await eventuallyOnMain("the stale action to fail and refresh the card") {
            host.store.notice?.contains("goal changed") == true && host.store.goal == newer && !host.store.busy
        }
        try host.expectRequest(.pause, fencedBy: original)
        #expect(host.snapshot.goal == newer, "the stale press did not apply Pause")
        try host.press("Pause")
        try await eventuallyOnMain("the refreshed press to pause") { host.goalRequests.count == 2 && host.store.goal?.state == .paused && !host.store.busy }
        try host.expectRequest(.pause, fencedBy: newer, index: 1)
        #expect(host.store.goal?.revision == newer.revision + 1)

        let changedState = Host(goal: original)
        defer { changedState.close() }
        try await changedState.ready()
        var paused = original
        paused.state = .paused
        changedState.snapshot.goal = paused
        changedState.snapshot.revision += 1
        try changedState.press("Pause")
        try await eventuallyOnMain("the old Working button to be rejected against a new Paused state") {
            changedState.store.notice?.contains("goal changed") == true && changedState.store.goal == paused && !changedState.store.busy
        }
        try changedState.expectRequest(.pause, fencedBy: original)
        #expect(changedState.snapshot.goal == paused, "a stale displayed state cannot apply the old action")
        try changedState.press("Resume")
        try await eventuallyOnMain("the refreshed Paused button to resume") { changedState.store.goal?.state == .working && !changedState.store.busy }
        try changedState.expectRequest(.resume, fencedBy: paused, index: 1)
    }
}

@MainActor
private extension AccessibilityNode {
    var goalIsEnabled: Bool {
        let selector = NSSelectorFromString("isAccessibilityEnabled")
        guard object.responds(to: selector) else { return false }
        typealias Call = @convention(c) (AnyObject, Selector) -> Bool
        return unsafeBitCast(object.method(for: selector), to: Call.self)(object, selector)
    }

}
