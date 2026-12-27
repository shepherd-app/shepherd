import AppKit
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdTestSupport
@testable import ShepherdUI
import SwiftUI
import Testing
@testable import ShepherdApp

/// The question dock in a real `ThreadView` whose pi is the scripted stub: pi's select, confirm,
/// input and editor questions take the composer's place and are answered with the dock's keys,
/// which reach pi as its dialogs take them. Key events are built and handed to the dock's key
/// monitor, never posted; typing goes through the focused field's input system.
@Suite("Question dock", .mainActorExclusive)
@MainActor
struct QuestionDockIntegrationTests {
    @Test func aSelectIsPickedByItsNumberAndAnsweredWithReturn() async throws {
        let thread = try await QuestionThread()
        defer { thread.close() }
        let keys = try await thread.ask("ask-choice")
        #expect(thread.store.dialogs.first?.options?.count == 3)

        #expect(keys.handle(thread.key("↩", keyCode: 36)) == false, "nothing picked: ↩ is not the dock's yet")
        #expect(keys.handle(thread.key("4", keyCode: 21)) == false, "no fourth option")
        #expect(keys.handle(thread.key("1", keyCode: 18)))
        #expect(keys.handle(thread.key("2", keyCode: 19)), "picking again moves the pick")
        #expect(thread.responses.isEmpty, "a pick is not an answer")
        #expect(keys.handle(thread.key("↩", keyCode: 36)))

        let response = try await thread.response()
        #expect(response["value"] as? String == "Leave them alone\nDeploy from a clean checkout beside it.", "the option exactly as offered")
        try await thread.waitForTheComposer()
    }

    @Test func severalRowsToggleByTheirNumbersAndReturnAnswersThemAll() async throws {
        let thread = try await QuestionThread()
        defer { thread.close() }
        let keys = try await thread.ask("question-several")

        #expect(keys.handle(thread.key("↩", keyCode: 36)) == false, "nothing picked")
        #expect(keys.handle(thread.key("1", keyCode: 18)))
        #expect(keys.handle(thread.key("2", keyCode: 19)))
        #expect(keys.handle(thread.key("3", keyCode: 20)), "past the maximum of two: taken, and nothing changes")
        #expect(keys.handle(thread.key("1", keyCode: 18)), "again unpicks")
        #expect(keys.handle(thread.key("3", keyCode: 20)))
        #expect(thread.responses.isEmpty, "a pick is not an answer")
        #expect(keys.handle(thread.key("↩", keyCode: 36)))

        #expect(try await thread.response()["values"] as? [String] == ["Lint", "Docs"])
        try await thread.waitForTheComposer()
    }

    /// VoiceOver hears which rows are picked.
    @Test func eachPickedRowSaysSo() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await QuestionDockIntegrationTests.rowsSayThePicks() }
        }
    }

    static func rowsSayThePicks() async throws {
        AccessibilityNode.enable()
        let thread = try await QuestionThread()
        defer { thread.close() }
        _ = try await thread.ask("question-several")
        let window = thread.window
        func selected() -> [String] {
            ["Unit", "Lint", "Docs"].filter { label in
                window.controls().contains { $0.role == ControlRole.button && $0.label == label && $0.isSelected }
            }
        }
        for label in ["Unit", "Docs"] { _ = try ControlPress.press(label, under: window.host) }
        try await eventuallyOnMain("two rows picked") { window.layout(); return selected() == ["Unit", "Docs"] }
        _ = try ControlPress.press("Unit", under: window.host)
        try await eventuallyOnMain("one unpicked") { window.layout(); return selected() == ["Docs"] }
    }

    @Test(arguments: [(key: "1", keyCode: UInt16(18), confirmed: true), (key: "2", keyCode: UInt16(19), confirmed: false)])
    func aConfirmAnswersAsItsNumberIsPressed(key: String, keyCode: UInt16, confirmed: Bool) async throws {
        let thread = try await QuestionThread()
        defer { thread.close() }
        let keys = try await thread.ask("ask")

        #expect(keys.handle(thread.key(key, keyCode: keyCode)))

        #expect(try await thread.response()["confirmed"] as? Bool == confirmed)
        try await thread.waitForTheComposer()
    }

    @Test func anInputTakesTheKeyboardAndAnswersWithWhatWasTyped() async throws {
        let thread = try await QuestionThread()
        defer { thread.close() }
        let keys = try await thread.ask("ask-input")
        try await eventuallyOnMain("the answer field to take the keyboard") { thread.focusedEditor != nil }

        thread.type("release/2.1")
        #expect(keys.handle(thread.key("1", keyCode: 18)) == false, "in its field, numbers type")
        #expect(keys.handle(thread.key("↩", keyCode: 36)))

        #expect(try await thread.response()["value"] as? String == "release/2.1")
        try await thread.waitForTheComposer()
    }

    @Test func anEditorStartsWithItsPrefillAndAnswersAsTyped() async throws {
        let thread = try await QuestionThread()
        defer { thread.close() }
        let keys = try await thread.ask("ask-editor")
        try await eventuallyOnMain("the editor field to take the keyboard") { thread.focusedEditor != nil }
        #expect(thread.focusedEditor?.string == "fix: typo")

        thread.type(" in the README")
        #expect(keys.handle(thread.key("↩", keyCode: 36, modifiers: .shift)) == false, "⇧↩ breaks the line")
        #expect(keys.handle(thread.key("↩", keyCode: 36)))

        #expect(try await thread.response()["value"] as? String == "fix: typo in the README")
    }

    /// Esc folds the dock to its one line, which still holds the composer's place; while hidden
    /// only Esc is the dock's, and Esc brings it back with the pick it had.
    @Test func escapeHidesTheQuestionToItsLineAndShowsItAgain() async throws {
        let thread = try await QuestionThread()
        defer { thread.close() }
        let keys = try await thread.ask("ask-choice")
        #expect(keys.handle(thread.key("1", keyCode: 18)))
        let open = try await thread.settledInset()

        #expect(keys.handle(thread.key("\u{1b}", keyCode: 53)))
        let hidden = try await thread.settledInset()
        #expect(hidden < open, "the dock folded: \(hidden) from \(open)")
        #expect(abs(hidden - (SHQuestionDockMetrics.hiddenHeight + AppLayout.composerBottom)) <= 1, "one 46pt line: \(hidden)")
        #expect(keys.handle(thread.key("2", keyCode: 19)) == false)
        #expect(keys.handle(thread.key("↩", keyCode: 36)) == false)
        #expect(thread.keyMonitor === keys && keys.watching && keys.window === thread.window.window, "hidden, it still takes Esc")

        #expect(keys.handle(thread.key("\u{1b}", keyCode: 53)))
        #expect(try await thread.settledInset() == open, "back as it was")
        #expect(thread.keyMonitor === keys && keys.watching && keys.window === thread.window.window)
        #expect(keys.handle(thread.key("↩", keyCode: 36)), "the pick survived hiding")
        #expect(try await thread.response()["value"] as? String == "Compare first (Recommended)\nDiff them against main; nothing is overwritten.")
    }

    // MARK: Questions with pictures (AskPics, AskPicsCloser)

    /// It opens with its recommended option picked, so ↩ at once answers that option exactly as it was offered.
    @Test func aPictureQuestionOpensOnItsRecommendedOptionAndReturnAnswersIt() async throws {
        let thread = try await QuestionThread()
        defer { thread.close() }
        let keys = try await thread.askWithPictures()
        #expect(keys.handle(thread.key("↩", keyCode: 36)), "the recommended option is picked as it opens")
        #expect(try await thread.response()["value"] as? String == QuestionThread.pictureOptions[0])
        try await thread.waitForTheComposer()
    }

    /// Keys 1–3 move the pick; looking closer, the view follows the pick and a tab switch picks; Esc folds the dock and
    /// brings it back as it was; ↩ answers the option on screen. Its own process, for the accessibility tree.
    @Test func aPictureQuestionsKeysTabsAndEscapeKeepThePickOnTheOptionInView() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await QuestionDockIntegrationTests.pickingWithPictures() }
        }
    }

    static func pickingWithPictures() async throws {
        AccessibilityNode.enable()
        let thread = try await QuestionThread()
        defer { thread.close() }
        let keys = try await thread.askWithPictures()
        let window = thread.window
        for (key, code) in [("2", UInt16(19)), ("3", UInt16(20)), ("1", UInt16(18))] {
            #expect(keys.handle(thread.key(key, keyCode: code)), "\(key) picks")
        }
        #expect(keys.handle(thread.key("5", keyCode: 23)) == false, "no fifth")

        _ = try ControlPress.press("Look closer at Floating pill", under: window.host)
        try await eventuallyOnMain("the closer look at Floating pill") { window.element("Picture of Floating pill") != nil }
        #expect(window.element("Floating pill")?.isSelected == true, "the tab in view")
        #expect(keys.handle(thread.key("3", keyCode: 20)))
        try await eventuallyOnMain("the view to follow the pick") { window.element("Picture of Talk mode") != nil }
        _ = try ControlPress.press("Words in the box", under: window.host)
        try await eventuallyOnMain("the tab to switch the picture") { window.element("Picture of Words in the box") != nil }
        _ = try ControlPress.press("Floating pill", under: window.host)
        try await eventuallyOnMain("the tab to switch back") { window.element("Picture of Floating pill") != nil }
        #expect(window.element("Floating pill")?.isSelected == true)

        #expect(keys.handle(thread.key("\u{1b}", keyCode: 53)))
        try await eventuallyOnMain("the dock to fold") { window.element("Picture of Floating pill") == nil }
        #expect(keys.handle(thread.key("↩", keyCode: 36)) == false, "folded, ↩ is not the dock's")
        #expect(keys.handle(thread.key("\u{1b}", keyCode: 53)))
        try await eventuallyOnMain("the dock back, still looking closer") { window.element("Picture of Floating pill") != nil }
        #expect(thread.responses.isEmpty)
        #expect(keys.handle(thread.key("↩", keyCode: 36)))
        // 3 was a key, which picks; the tabs after it only looked.
        #expect(try await thread.response()["value"] as? String == QuestionThread.pictureOptions[2], "the pick, not the tab on screen")
    }

    /// VoiceOver lands on a card's button, so the button says which option is picked.
    @Test func aPictureCardsButtonSaysWhetherItIsPicked() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await QuestionDockIntegrationTests.cardsSayThePick() }
        }
    }

    static func cardsSayThePick() async throws {
        AccessibilityNode.enable()
        let thread = try await QuestionThread()
        defer { thread.close() }
        _ = try await thread.askWithPictures()
        let window = thread.window
        let first = "Words in the box"
        func buttons(_ label: String) -> [Control] {
            window.controls().filter { $0.role == ControlRole.button && $0.label == label }
        }
        func holdsLookCloser(_ node: AccessibilityNode) -> Bool {
            node.label?.hasPrefix("Look closer") == true || node.children.contains { holdsLookCloser($0) }
        }
        try await eventuallyOnMain("the cards") { window.layout(); return !buttons("Floating pill").isEmpty }
        #expect(buttons(first).count == 1)
        #expect(buttons(first).allSatisfy { !holdsLookCloser($0.node) }, "the button itself, not the card around it")
        #expect(!window.elements().contains { $0.role == ControlRole.group && $0.label == first }, "said once")
        #expect(buttons(first).first?.isSelected == true, "the recommended option is picked as it opens")
        #expect(buttons("Floating pill").first?.isSelected == false)

        _ = try ControlPress.press("Floating pill", under: window.host)
        try await eventuallyOnMain("the pick to move") { window.layout(); return buttons("Floating pill").first?.isSelected == true }
        #expect(buttons(first).first?.isSelected == false)

        _ = try ControlPress.press("Look closer at Floating pill", under: window.host)
        try await eventuallyOnMain("the closer look") { window.element("Picture of Floating pill") != nil }
    }

    // MARK: A picture full screen (AskFullMac)

    /// Full screen only looks: ↩ does nothing, a number looks without picking, "Pick this" picks and leaves, Esc
    /// leaves, and the dock under it answers as before. The host's sharper drawing replaces the dock's.
    @Test func aPictureFullScreenLooksPicksAndLeavesWithoutAnswering() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await QuestionDockIntegrationTests.lookingFullScreen() }
        }
    }

    static func lookingFullScreen() async throws {
        AccessibilityNode.enable()
        let center = QuestionFullScreenCenter()
        let thread = try await QuestionThread(fullScreen: center)
        defer { thread.close() }
        let dockKeys = try await thread.askWithPictures(width: 3200, height: 1200)
        let window = thread.window
        _ = try ControlPress.press("Look closer at Floating pill", under: window.host)
        try await eventuallyOnMain("the closer look") { window.element("Full screen") != nil }

        _ = try ControlPress.press("Full screen", under: window.host)
        let state = try #require(center.state)
        #expect(state.looking == 2 && state.picked == 1, "looking closer did not pick")
        try await eventuallyOnMain("the sharper drawing") { window.layout(); return state.image?.width == 3200 }
        try await eventuallyOnMain("the window to take the keys") {
            window.layout()
            return !dockKeys.watching && thread.keyMonitor != nil && thread.keyMonitor !== dockKeys
        }
        let keys = try #require(thread.keyMonitor)

        let stage = try #require(thread.views(SHPictureScrollView.self).first)
        #expect([stage, stage.contentView, stage.documentView].allSatisfy { $0?.acceptsFirstResponder == false },
                "a click or drag on the picture takes no keyboard")
        try await eventuallyOnMain("the whole picture") { window.layout(); return abs(stage.shownScale - 884.0 / 1600) < 0.001 }
        _ = try ControlPress.press("100%", under: window.host)
        try await eventuallyOnMain("its own size") { window.layout(); return abs(stage.shownScale - 1) < 0.001 }
        _ = try ControlPress.press("Zoom in", under: window.host)
        try await eventuallyOnMain("one step closer") { window.layout(); return abs(stage.shownScale - 1.25) < 0.001 }
        _ = try ControlPress.press("Fit", under: window.host)
        try await eventuallyOnMain("whole again") { window.layout(); return abs(stage.shownScale - 884.0 / 1600) < 0.001 }

        #expect(keys.handle(thread.key("↩", keyCode: 36)), "taken here, so nothing under it hears it")
        #expect(keys.handle(thread.key("3", keyCode: 20)))
        #expect(state.looking == 3)
        try await eventuallyOnMain("Pick this for another option") { window.layout(); return window.element("Pick this") != nil }
        #expect(state.picked == 1, "looking is not picking")
        #expect(thread.responses.isEmpty)

        _ = try ControlPress.press("Pick this", under: window.host)
        #expect(center.state == nil)
        try await eventuallyOnMain("the dock to show the new pick") {
            window.layout()
            return window.element("Picture of Talk mode") != nil && window.element("Pick this") == nil && dockKeys.watching
        }

        _ = try ControlPress.press("Full screen", under: window.host)
        try await eventuallyOnMain("full screen again") { window.layout(); return !dockKeys.watching && thread.keyMonitor != nil }
        let again = try #require(thread.keyMonitor)
        #expect(again.handle(thread.key("1", keyCode: 18)))
        #expect(again.handle(thread.key("\u{1b}", keyCode: 53)))
        #expect(center.state == nil, "Esc leaves; it does not fold the question")
        try await eventuallyOnMain("the dock's keys back") { window.layout(); return dockKeys.watching }
        #expect(window.element("Picture of Talk mode") != nil, "looking at another did not pick it")
        #expect(thread.responses.isEmpty)
        #expect(dockKeys.handle(thread.key("↩", keyCode: 36)))
        #expect(try await thread.response()["value"] as? String == QuestionThread.pictureOptions[2])
    }

    /// Words typed before Look closer are still the answer after tabs, full screen, Esc and Back: looking picks nothing.
    @Test func lookingKeepsTheWordsTypedFirst() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await QuestionDockIntegrationTests.wordsThenLooking() }
        }
    }

    static func wordsThenLooking() async throws {
        AccessibilityNode.enable()
        let center = QuestionFullScreenCenter()
        let thread = try await QuestionThread(fullScreen: center)
        defer { thread.close() }
        let dockKeys = try await thread.askWithPictures()
        let window = thread.window
        #expect(dockKeys.handle(thread.key("4", keyCode: 21)), "Something else…")
        try await eventuallyOnMain("its field to take the keyboard") { thread.focusedEditor != nil }
        thread.type("a ticker instead")

        _ = try ControlPress.press("Look closer at Floating pill", under: window.host)
        try await eventuallyOnMain("the closer look") { window.layout(); return window.element("Full screen") != nil }
        _ = try ControlPress.press("Talk mode", under: window.host)
        try await eventuallyOnMain("another tab") { window.layout(); return window.element("Picture of Talk mode") != nil }
        _ = try ControlPress.press("Full screen", under: window.host)
        let state = try #require(center.state)
        #expect(state.picked == nil, "the words are the answer: no option is")
        try await eventuallyOnMain("the window to take the keys") { window.layout(); return !dockKeys.watching && thread.keyMonitor != nil }
        let keys = try #require(thread.keyMonitor)
        #expect(keys.handle(thread.key("1", keyCode: 18)))
        #expect(keys.handle(thread.key("\u{1b}", keyCode: 53)))
        try await eventuallyOnMain("the dock's keys back") { window.layout(); return dockKeys.watching }

        _ = try ControlPress.press("Back", under: window.host)
        func card(_ label: String) -> Control? {
            window.controls().first { $0.role == ControlRole.button && $0.label == label }
        }
        let names = ["Words in the box", "Floating pill", "Talk mode"]
        try await eventuallyOnMain("the cards") { window.layout(); return names.allSatisfy { card($0) != nil } }
        #expect(names.allSatisfy { card($0)?.isSelected == false }, "nothing was picked by looking")
        #expect(thread.views(NSTextField.self).contains { $0.stringValue == "a ticker instead" }, "the words are still there")
        #expect(thread.responses.isEmpty)
        #expect(dockKeys.handle(thread.key("↩", keyCode: 36)))
        #expect(try await thread.response()["value"] as? String == "a ticker instead")
    }

    /// Full screen left for another pane or thread, or left just before another view took the keyboard: the field it
    /// would give back is not taken from whoever has it now.
    @Test func fullScreenNeverTakesTheKeyboardFromTheNextView() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await QuestionDockIntegrationTests.switchingAway() }
        }
    }

    static func switchingAway() async throws {
        AccessibilityNode.enable()
        let center = QuestionFullScreenCenter()
        let thread = try await QuestionThread(fullScreen: center)
        defer { thread.close() }
        let dockKeys = try await thread.askWithPictures()
        let window = thread.window
        _ = try ControlPress.press("Look closer at Floating pill", under: window.host)
        try await eventuallyOnMain("the closer look") { window.layout(); return window.element("Full screen") != nil }

        func writeInTheField() async throws {
            try await eventuallyOnMain("the dock's keys") { window.layout(); return dockKeys.watching }
            #expect(dockKeys.handle(thread.key("4", keyCode: 21)))
            try await eventuallyOnMain("the dock's field to take the keyboard") { thread.focusedEditor != nil }
        }
        func openFullScreen() async throws {
            _ = try ControlPress.press("Full screen", under: window.host)
            try await eventuallyOnMain("the window to take the keys") {
                window.layout()
                return thread.focusedEditor == nil && !dockKeys.watching && thread.keyMonitor != nil
            }
        }
        /// Long enough for anything queued as the picture closed to have run.
        func settle() async throws {
            for _ in 0..<20 {
                window.layout()
                try await Task.sleep(for: .milliseconds(10))
            }
        }

        // Another pane of this thread, then another thread: each takes the keyboard as this one loses it.
        for (place, active) in [("another pane", true), ("another thread", false)] {
            try await writeInTheField()
            try await openFullScreen()
            thread.place.active = active
            thread.place.focused = false
            try await eventuallyOnMain("the picture to leave with \(place)") { window.layout(); return center.state == nil }
            try await settle()
            #expect(thread.otherViewHasKeyboard, "\(place) keeps the keyboard")
            thread.place.active = true
            thread.place.focused = true
            window.window.makeFirstResponder(nil)
        }

        // Left with Esc, and something else takes the keyboard before the queued restore runs.
        try await writeInTheField()
        try await openFullScreen()
        #expect(try #require(thread.keyMonitor).handle(thread.key("\u{1b}", keyCode: 53)))
        #expect(thread.claimKeyboardElsewhere())
        try await settle()
        #expect(thread.otherViewHasKeyboard, "what took the keyboard keeps it")
    }

    /// Words typed in "Something else…" and the field's keyboard are as they were after full screen; a question
    /// answered elsewhere takes the picture with it.
    @Test func fullScreenGivesBackTheFieldAndLeavesWithItsQuestion() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await QuestionDockIntegrationTests.draftThroughFullScreen() }
        }
    }

    static func draftThroughFullScreen() async throws {
        AccessibilityNode.enable()
        let center = QuestionFullScreenCenter()
        let thread = try await QuestionThread(fullScreen: center)
        defer { thread.close() }
        let dockKeys = try await thread.askWithPictures()
        let window = thread.window
        _ = try ControlPress.press("Look closer at Floating pill", under: window.host)
        try await eventuallyOnMain("the closer look") { window.element("Full screen") != nil }
        #expect(dockKeys.handle(thread.key("4", keyCode: 21)), "Something else…")
        try await eventuallyOnMain("its field to take the keyboard") { thread.focusedEditor != nil }
        thread.type("a ticker instead")

        _ = try ControlPress.press("Full screen", under: window.host)
        try await eventuallyOnMain("the keyboard to leave the field") { window.layout(); return thread.focusedEditor == nil }
        try await eventuallyOnMain("the window to take the keys") { window.layout(); return !dockKeys.watching && thread.keyMonitor != nil }
        #expect(try #require(thread.keyMonitor).handle(thread.key("\u{1b}", keyCode: 53)))
        try await eventuallyOnMain("the field to have the keyboard again, with its words") {
            window.layout()
            return thread.focusedEditor?.string == "a ticker instead"
        }

        _ = try ControlPress.press("Full screen", under: window.host)
        #expect(center.state != nil)
        let store = thread.store
        let dialog = try #require(store.dialogs.first), session = try #require(store.session)
        let skip = try #require(NativeQuestionPrompt(dialog: dialog).dialogAnswer(.skip))
        await store.answer(dialogID: dialog.id, sessionID: session.piSessionID, generation: session.generation, answer: skip)
        try await eventuallyOnMain("the picture to leave with the question") { window.layout(); return center.state == nil }
    }

    /// The dock's keys are plain: ⌘1 still selects an agent, and a key pressed while another
    /// field has the keyboard stays there.
    @Test func chordsAndOtherFieldsKeepTheirKeys() async throws {
        let thread = try await QuestionThread()
        defer { thread.close() }
        let keys = try await thread.ask("ask-choice")

        #expect(keys.handle(thread.key("1", keyCode: 18, modifiers: .command)) == false)
        #expect(keys.handle(thread.key("1", keyCode: 18, modifiers: .option)) == false)
        let other = NSTextView()
        thread.window.host.addSubview(other)
        defer { other.removeFromSuperview() }
        #expect(thread.window.window.makeFirstResponder(other))
        #expect(keys.handle(thread.key("1", keyCode: 18)) == false, "the other field keeps it")
    }

    /// A subagent never asks the user: one that asked its parent says so on its tray row and leaves the
    /// composer alone (no dock, no Answer), while pi's own question still takes the composer's place.
    @Test func aSubagentsQuestionNeverTakesTheComposerAndPisOwnStillDoes() async throws {
        let thread = try await QuestionThread()
        defer { thread.close() }
        let question = ChildQuestion(text: "Rename the new ones, or replace the old ones everywhere?", options: ["Replace everywhere", "Rename new ones"])
        try thread.publish([ChildRun(runID: "native-1", label: "reviewer: check", state: "complete", needsAttention: true, role: "reviewer",
                                     question: question, task: "check")])
        let store = thread.store
        try await eventuallyAsync("the asked subagent to reach the thread") {
            await store.refresh()
            return store.subagents.contains { $0.runID == "native-1" }
        }
        try await eventuallyOnMain("the tray to say the subagent asked its parent") {
            store.tray?.rows.first?.line == .asked("Rename the new ones, or replace the old ones everywhere?")
        }
        thread.window.layout()
        #expect(thread.keyMonitor == nil, "no question dock takes the composer's place")
        #expect(store.dialogs.isEmpty)
        #expect(nativeRunPhase(try #require(store.subagents.first)) == .asked)

        // pi's own question still takes the composer's place, and is answered as always.
        let keys = try await thread.ask("ask")
        #expect(store.dialogs.count == 1)
        #expect(keys.handle(thread.key("1", keyCode: 18)))
        #expect(try await thread.response()["confirmed"] as? Bool == true)
        try await thread.waitForTheComposer()
        #expect(store.tray?.rows.first?.line == .asked("Rename the new ones, or replace the old ones everywhere?"), "and the subagent still waits on its parent")
    }

    /// Stopping is how a question is refused: pi gets the cancelled answer, then the abort.
    @Test func stoppingRefusesTheQuestion() async throws {
        let thread = try await QuestionThread()
        defer { thread.close() }
        _ = try await thread.ask("select")

        await thread.store.abort()

        #expect(try await thread.response()["cancelled"] as? Bool == true)
        try await thread.waitForTheComposer()
    }

    /// Skip answers nothing: pi's dialog is cancelled, so the agent hears you didn't answer.
    @Test func skipCancelsTheQuestion() async throws {
        AccessibilityNode.enable()
        let thread = try await QuestionThread()
        defer { thread.close() }
        _ = try await thread.ask("ask-choice")
        try await eventuallyOnMain("Skip to be offered") {
            thread.window.layout()
            return thread.window.controls().contains { $0.label == "Skip" }
        }

        try thread.window.press("Skip")

        #expect(try await thread.response()["cancelled"] as? Bool == true)
        try await thread.waitForTheComposer()
    }
}

/// A `ThreadView` on a live stub pi, focused, in an off-screen window.
@MainActor
final class QuestionThread {
    let app: AppHarness
    let store: NativeThreadStore
    let window: OffscreenWindow
    let log: URL
    let agentID: AgentID
    /// The children extension's connection, once a test has published runs as it.
    private var children: ExtensionClient?
    static let size = CGSize(width: 900, height: 700)
    /// Where a picture opens full screen, drawn over the thread as the window draws it; nil draws none.
    let fullScreen: QuestionFullScreenCenter?
    /// Whether the thread is on screen and has the keyboard, as a switch of thread or pane moves them.
    let place = ThreadPlace()
    /// Where the next pane's or thread's keyboard goes.
    private let otherView = OtherView()

    init(fullScreen: QuestionFullScreenCenter? = nil) async throws {
        self.fullScreen = fullScreen
        app = try AppHarness()
        log = app.dir.appendingPathComponent("pi.log")
        let space = Fixture.space(path: app.dir.path)
        let agent = try await app.liveAgent(in: space, log: log)
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: [agent]))
        agentID = agent.agent.id
        store = vm.threadStores.store(for: agent.agent.id)
        let server = app.server, id = agent.agent.id
        let thread = PlacedThread(place: place, other: otherView, store: store,
                                  request: { try await server.nativeThread(agentID: id, request: $0) })
        window = if let fullScreen {
            OffscreenWindow(size: Self.size, dark: true, thread
                .overlay { QuestionFullScreenOverlay(center: fullScreen) }
                .environment(\.questionFullScreen, fullScreen))
        } else {
            OffscreenWindow(size: Self.size, dark: true, thread)
        }
        let store = store
        try await eventuallyOnMain("the thread to connect") { store.ready }
    }

    var otherViewHasKeyboard: Bool { window.window.firstResponder === otherView }

    func claimKeyboardElsewhere() -> Bool { window.window.makeFirstResponder(otherView) }

    /// Speaks as the agent's children extension: publishes `runs` as its subagents.
    func publish(_ runs: [ChildRun]) throws {
        let client = try ExtensionClient(path: app.scratch.socketPath)
        try client.send(.helloChildren(agentID: agentID))
        try client.send(.setAgentChildren(agentID: agentID, children: runs))
        children = client
    }

    /// Sends `prompt` and waits for pi's question to take the composer's place: the dock's key
    /// monitor, watching.
    func ask(_ prompt: String) async throws -> QuestionKeyMonitor {
        await store.send(text: prompt)
        let store = store
        try await eventuallyAsync("pi's question to reach the thread") {
            await store.refresh()
            return !store.dialogs.isEmpty
        }
        var found: QuestionKeyMonitor?
        try await eventuallyOnMain("the question dock to take the keyboard") {
            window.layout()
            found = keyMonitor
            return found?.watching == true && found?.window != nil
        }
        return try #require(found)
    }

    /// ask_user's options, as the dock offers them.
    static let pictureOptions = ["Words in the box (Recommended)\nThey appear as you talk", "Floating pill\nThey wait in a pill until you let go",
                                 "Talk mode\nThe composer becomes a voice panel"]

    /// pi asks ask_user's question with a picture for each option (image files in the thread's folder), and its pictures
    /// are drawn.
    func askWithPictures(width: Int = 1120, height: Int = 440) async throws -> QuestionKeyMonitor {
        var specs: [[String: String]] = []
        for index in 0..<3 {
            let file = app.dir.appendingPathComponent("option-\(index + 1).png")
            try Self.png(width: width, height: height, shade: CGFloat(index) / 3).write(to: file)
            specs.append(["path": file.path])
        }
        let options = String(decoding: try JSONSerialization.data(withJSONObject: Self.pictureOptions), as: UTF8.self)
        let pictures = String(decoding: try JSONSerialization.data(withJSONObject: specs), as: UTF8.self)
        let dialog: [String: Any] = ["method": "input", "placeholder": "Say anything",
                                  "title": "How should the composer show dictation?\n\nOptions:\n\(options)\n\nPictures:\n\(pictures)"]
        try JSONSerialization.data(withJSONObject: ["prompts": ["ask-pictures": [["ask": dialog]]]])
            .write(to: app.dir.appendingPathComponent("project-script.json"))
        let keys = try await self.ask("ask-pictures")
        let store = store
        try await eventuallyAsync("the pictures to be drawn") {
            await store.refresh()
            let pictures = store.dialogs.first?.pictures ?? []
            return pictures.count == 3 && pictures.allSatisfy { $0.imageID != nil }
        }
        return keys
    }

    static func png(width: Int, height: Int, shade: CGFloat) -> Data {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: shade, green: 0.5, blue: 1 - shade, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
    }

    /// The dock's key monitor (with a full screen picture up, the one taking keys: the window's).
    var keyMonitor: QuestionKeyMonitor? {
        let monitors: [QuestionKeyMonitor] = views(QuestionKeyReader.Reader.self).compactMap(\.monitor)
        return monitors.first(where: \.watching) ?? (fullScreen == nil ? monitors.first : nil)
    }

    func views<V: NSView>(_ type: V.Type) -> [V] {
        func find(_ view: NSView) -> [V] {
            (view as? V).map { [$0] } ?? view.subviews.flatMap(find)
        }
        return find(window.host)
    }

    /// A key press in this window, built but never posted.
    func key(_ characters: String, keyCode: UInt16, modifiers: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.window.windowNumber,
                         context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)!
    }

    var focusedEditor: NSTextView? { window.window.firstResponder as? NSTextView }

    /// Types at the end of the focused field, as the input system inserts it.
    func type(_ text: String) {
        guard let editor = focusedEditor else { return }
        editor.insertText(text, replacementRange: NSRange(location: (editor.string as NSString).length, length: 0))
    }

    /// What pi was answered with, in order.
    var responses: [[String: Any]] {
        guard let data = try? Data(contentsOf: log) else { return [] }
        return data.split(separator: UInt8(ascii: "\n"))
            .compactMap { try? JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] }
            .filter { $0["type"] as? String == "extension_ui_response" }
    }

    /// pi's one answer, once it has read it.
    func response() async throws -> [String: Any] {
        try await eventuallyOnMain("pi to read the answer") { !self.responses.isEmpty }
        #expect(responses.count == 1)
        return responses[0]
    }

    /// The question is gone and the composer's field is back.
    func waitForTheComposer() async throws {
        let store = store
        try await eventuallyAsync("the question to leave the thread") {
            await store.refresh()
            return store.dialogs.isEmpty
        }
        try await eventuallyOnMain("the dock to go") { self.window.layout(); return self.keyMonitor == nil }
    }

    /// The composer's height without the transcript gap, once it holds still.
    func settledInset() async throws -> CGFloat {
        var last = CGFloat.nan, still = 0
        try await eventuallyOnMain("the composer to settle", poll: .milliseconds(20)) {
            window.layout()
            let inset = (ListPerf.scrollView(in: window)?.contentInsets.bottom ?? .nan) - AppLayout.composerTranscriptGap
            still = inset == last ? still + 1 : 0
            last = inset
            return still >= 5
        }
        return last
    }

    func close() {
        children?.closeConnection()
        store.stop()
        window.close()
        app.stop()
    }
}

@MainActor @Observable
final class ThreadPlace {
    var active = true
    var focused = true
}

/// Stands in for the next pane or thread: a view that takes the keyboard in the same update the thread loses it.
final class OtherView: NSView {
    override var acceptsFirstResponder: Bool { true }
}

private struct PlacedThread: View {
    let place: ThreadPlace
    let other: OtherView
    let store: NativeThreadStore
    let request: NativeThreadStore.Request

    var body: some View {
        ThreadView(store: store, active: place.active, isFocused: place.focused, request: request, commandKey: "question")
            .background(alignment: .bottomTrailing) { OtherPane(view: other, takes: !place.focused).frame(width: 1, height: 1) }
    }
}

private struct OtherPane: NSViewRepresentable {
    let view: OtherView
    let takes: Bool

    final class Coordinator { var took = false }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> OtherView { view }

    func updateNSView(_ view: OtherView, context: Context) {
        // Once, as it gets the place: a later update must not take the keyboard back for it.
        if takes, !context.coordinator.took { view.window?.makeFirstResponder(view) }
        context.coordinator.took = takes
    }
}
