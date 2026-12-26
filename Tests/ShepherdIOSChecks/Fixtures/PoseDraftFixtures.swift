import Foundation
import UIKit
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

// What is half typed, across iPhone Duo's poses. Run posed: `-f open` or `-f closed`, and `duo-keep-keyboard-laptop` with
// `-f open -r landscape`. Each screen moves the hinge itself; without one it says the pose part was not run.
@MainActor
enum PoseDraftFixtures {
    static var screens: [FixtureScreen] {
        let thread = FixtureData.ref(FixtureData.preview)
        let live = SubagentFixtures.ref(SubagentFixtures.restyle)
        let run = SubagentsRoute.run(live, runID: SubagentFixtures.worker)
        return [
            FixtureScreen(name: "duo-keep-keyboard", hosts: ThreadFixtures.hosts(), routes: [.thread(thread)],
                          prepare: { app in await keyboard(app, thread: thread) }),
            FixtureScreen(name: "duo-keep-keyboard-laptop", hosts: ThreadFixtures.hosts(), routes: [.thread(thread)],
                          prepare: { app in await laptop(app, thread: thread) }),
            // Typed, hidden and shown again, then across the poses. The hide part runs on every device.
            FixtureScreen(name: "duo-keep-question", hosts: ThreadFixtures.hosts(dock: ThreadFixtures.input()),
                          routes: [.thread(FixtureData.ref(FixtureData.dock))],
                          prepare: { app in await question(app, thread: FixtureData.ref(FixtureData.dock)) }),
            FixtureScreen(name: "duo-keep-reply", hosts: SubagentFixtures.hosts(), routes: [.thread(live), .subagents(run)],
                          prepare: { app in await reply(app, run: run) }),
            FixtureScreen(name: "duo-keep-review", hosts: IssuesPRsFixture.hosts(), routes: [.forge(.list)],
                          prepare: { app in await review(app) }),
            // Chosen, then across the poses. The merge part runs on every device.
            FixtureScreen(name: "duo-keep-merge", hosts: mergingHosts(), routes: [.forge(.list)],
                          prepare: { app in await merge(app) }),
            // A queued message being edited. Leaving the thread is checked where the window ends compact (every iPhone).
            FixtureScreen(name: "duo-keep-queue-edit", hosts: queueHosts(), routes: [.thread(FixtureData.ref(FixtureData.extensions))],
                          prepare: { app in await queueEdit(app, laptop: false) }),
            FixtureScreen(name: "duo-keep-queue-edit-laptop", hosts: queueHosts(), routes: [.thread(FixtureData.ref(FixtureData.extensions))],
                          prepare: { app in await queueEdit(app, laptop: true) }),
            // Runs on every device.
            FixtureScreen(name: "duo-keep-issue", hosts: twoRepositories(), routes: [.forge(.list)],
                          prepare: { app in await issue(app) }),
        ]
    }

    static let draft = "Also cover the empty state"
    static let caret = NSRange(location: 4, length: 0)

    /// Moves the hinge and waits for what it makes; false where there is no hinge to move.
    static func pose(_ name: String, until done: () -> Bool) async -> Bool {
        print("FIXTURE POSE \(name)")
        fflush(stdout)
        let deadline = Date().addingTimeInterval(20)
        while !done(), Date() < deadline { try? await Task.sleep(for: .milliseconds(50)) }
        guard done() else {
            FixtureCheck.check(true, "not run, the pose never became \(name) (needs -f on iPhone Duo)")
            return false
        }
        try? await Task.sleep(for: .seconds(2))
        return true
    }

    /// Shuts or opens the Duo and then puts it back, running `each` after both moves.
    @discardableResult
    static func shutAndOpen(_ app: MobileApp, each: (String) async -> Void) async -> Bool {
        let start = app.navigator.layout
        let moves: [(String, MobileNavigator.Layout)] = start == .pad ? [("closed", .phone), ("open", .pad)] : [("open", .pad), ("closed", .phone)]
        for (name, layout) in moves {
            guard await pose(name, until: { app.navigator.layout == layout }) else { return false }
            await each(name)
        }
        return true
    }

    /// The editable fields on screen but the composer's.
    private static func entries() -> [UIView] {
        var found: [UIView] = []
        func walk(_ view: UIView) {
            guard !view.isHidden, view.alpha >= 0.01 else { return }
            if view is UITextField { found.append(view) }
            if let field = view as? UITextView, field.isEditable, !(field is ComposerPasteTextView) { found.append(field) }
            view.subviews.forEach(walk)
        }
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).forEach(walk)
        return found
    }

    private static func holds(_ text: String) -> Bool {
        entries().contains { (($0 as? UITextField)?.text ?? ($0 as? UITextView)?.text) == text }
    }

    /// Types into the frontmost field and puts the keyboard away.
    static func enter(_ text: String, into name: String) async {
        await FixtureCheck.wait(name, seconds: 20) { !entries().isEmpty }
        try? await Task.sleep(for: .seconds(1))
        let field = entries().last
        field?.becomeFirstResponder()
        (field as? UIKeyInput)?.insertText(text)
        try? await Task.sleep(for: .seconds(1))
        field?.resignFirstResponder()
        FixtureCheck.check(holds(text), "\(name) takes the typed words")
    }

    static func question(_ app: MobileApp, thread: AgentRef) async {
        await enter("v2.0", into: "the answer field")
        let store = app.threads.store(for: thread)
        guard let session = store.session, let dialog = store.dialogs.first else { return FixtureCheck.check(false, "the question is waiting") }
        let state = ComposerStates.shared.state(for: thread)
        state.questionHiding.hide(session.key + ":" + dialog.id)
        try? await Task.sleep(for: .seconds(1))
        state.questionHiding.show()
        try? await Task.sleep(for: .seconds(1))
        FixtureCheck.check(holds("v2.0"), "hidden and shown, the typed answer stays")
        await shutAndOpen(app) { FixtureCheck.check(holds("v2.0"), "\($0), the typed answer stays") }
    }

    static func reply(_ app: MobileApp, run: SubagentsRoute) async {
        let navigator = app.navigator
        await enter("Keep the header", into: "the reply field")
        func again(_ when: String) async {
            navigator.open(.subagents(run))
            try? await Task.sleep(for: .seconds(2))
            FixtureCheck.check(holds("Keep the header"), "\(when), the reply stays")
        }
        // Another tab of the side pane and back, on any regular width.
        if navigator.layout == .pad {
            navigator.sidePane.show(.changes)
            try? await Task.sleep(for: .seconds(1))
            await again("back from Changes")
        }
        await shutAndOpen(app) { await again($0) }
    }

    static func review(_ app: MobileApp) async {
        let key = IssuesPRsFixture.key(.pullRequest, 31)
        let store = ForgeStore.of(app.hosts)
        await IssuesPRsFixture.open(app, key, tab: .summary, sheet: .review)
        await enter("Looks right", into: "the review")
        store.reviewDrafts[key]?.verdict = .approve
        await shutAndOpen(app) { when in
            try? await Task.sleep(for: .seconds(2))
            FixtureCheck.check(holds("Looks right") && store.reviewDrafts[key]?.verdict == .approve, "\(when), the review and its verdict stay")
        }
    }

    /// #31 with nothing in its way, so it merges now; the merge is taken (`accepts` records it) and every other change refused as ever.
    private static func mergingHosts() -> [FixtureHostData] {
        var hosts = IssuesPRsFixture.hosts()
        hosts[0].forge = { request in
            guard case .pullRequest = request else { return IssuesPRsFixture.answer(request, state: .open, empty: false) }
            var detail = IssuesPRsFixture.pull31(.open)
            detail.reviewers = []
            detail.checks = []
            detail.summary.reviewDecision = nil
            return .pullRequest(detail)
        }
        hosts[0].accepts = { request in
            guard case .forge(let id, .merge) = request else { return nil }
            return .forgeResult(id: id, result: .ok)
        }
        return hosts
    }

    static func merge(_ app: MobileApp) async {
        let key = IssuesPRsFixture.key(.pullRequest, 31)
        await IssuesPRsFixture.open(app, key, tab: .summary, sheet: .merge)
        let title = ForgePresentation.title(.rebase)
        // The method's row is selected; the button that sends it reads the same and isn't.
        func drawn(selected: Bool) -> NSObject? {
            SidebarAutomationsCheck.all.first { $0.accessibilityLabel == title && $0.accessibilityTraits.contains(.selected) == selected }
        }
        SidebarAutomationsCheck.enableAccessibility()
        let chosen = ForgeMergeDraft(method: .rebase, whenReady: false, deleteBranch: false, removesWorktree: false)
        let window = app.navigator.forgeWindow
        // Swiped away, which is the sheet's binding going nil, then opened again.
        window.mergeDraft = chosen
        window.sheet = nil
        try? await Task.sleep(for: .seconds(1))
        window.sheet = ForgeSheet(key: key, kind: .merge)
        try? await Task.sleep(for: .seconds(1))
        FixtureCheck.check(window.mergeDraft == ForgeMergeDraft(), "a dismissed merge sheet opens with the defaults")
        window.mergeDraft = chosen
        await shutAndOpen(app) { when in
            try? await Task.sleep(for: .seconds(2))
            FixtureCheck.check(window.mergeDraft == chosen, "\(when), the merge choices stay")
            FixtureCheck.check(drawn(selected: true) != nil, "\(when), the sheet draws the chosen method")
        }
        await FixtureCheck.wait("the merge button", seconds: 10) { drawn(selected: false) != nil }
        FixtureCheck.check(drawn(selected: false)?.accessibilityActivate() == true, "the merge is sent")
        await FixtureCheck.wait("the merge to be taken", seconds: 15) { window.sheet == nil }
        let sent = FixtureHost.running(FixtureData.studio)?.accepted.compactMap { request -> RemoteForgeRequest? in
            if case .forge(_, let change) = request { return change }
            return nil
        }
        FixtureCheck.check(sent == [.merge(ref: key.ref, method: .rebase, whenReady: false, deleteBranch: false)],
              "the merge sent carries the chosen method and keeps the branch")
    }

    /// A working thread with messages queued, whose host takes queue changes (`accepts` records them).
    private static func queueHosts() -> [FixtureHostData] {
        var hosts = ThreadFixtures.hosts(running: ThreadFixtures.queued())
        hosts[0].accepts = { request in
            guard case .nativeThread(let id, _, .queue(_, _, let operation, _)) = request else { return nil }
            return .nativeThread(id: id, result: .accepted(operationID: operation))
        }
        return hosts
    }

    private static func releases() -> Int {
        FixtureHost.running(FixtureData.studio)?.accepted.filter { request in
            if case .nativeThread(_, _, .queue(_, _, _, .hold(_, false))) = request { return true }
            return false
        }.count ?? 0
    }

    static func queueEdit(_ app: MobileApp, laptop: Bool) async {
        let navigator = app.navigator
        let ref = FixtureData.ref(FixtureData.extensions)
        let store = app.threads.store(for: ref)
        await FixtureCheck.wait("the queue", seconds: 20) { store.isLive && !store.queue.isEmpty }
        let presentation = navigator.composerPresentation.state(for: ref)
        guard let message = store.queue.first(where: { $0.id == ThreadFixtures.second }),
              ComposerStates.shared.state(for: ref).beginQueueEdit(message, presentation: presentation)
        else { return FixtureCheck.check(false, "the editor opens") }
        await store.holdQueued(message.id, true)
        presentation.editText = "Typed, not saved"
        try? await Task.sleep(for: .seconds(1))
        func kept(_ when: String) {
            FixtureCheck.check(presentation.editing?.id == message.id && presentation.editText == "Typed, not saved", "\(when), the queued message's edit stays")
            FixtureCheck.check(releases() == 0, "\(when), the message stays held")
        }
        if laptop {
            guard navigator.layout == .pad else { return FixtureCheck.check(true, "not run, this needs the open Duo (-f open -r landscape)") }
            guard await pose("book", until: { navigator.sidePane.arranged == ref }) else { return }
            kept("in the laptop pose")
            navigator.sidePane.arranged = nil
            try? await Task.sleep(for: .seconds(2))
            kept("after Back")
            return
        }
        await shutAndOpen(app) { kept($0) }
        guard navigator.layout == .phone else { return FixtureCheck.check(true, "not run, leaving the thread is checked where the window ends compact") }
        navigator.popToRoot()
        await FixtureCheck.wait("the editor to close", seconds: 10) { presentation.editing == nil }
        await FixtureCheck.wait("the release", seconds: 10) { releases() > 0 }
        try? await Task.sleep(for: .seconds(1))
        FixtureCheck.check(releases() == 1, "leaving the thread lets the message go, once")
    }

    private static func twoRepositories() -> [FixtureHostData] {
        var hosts = IssuesPRsFixture.hosts()
        hosts[0].forge = { request in
            guard case .repos = request else { return IssuesPRsFixture.answer(request, state: .open, empty: false) }
            return .repos([ForgeRepo(nameWithOwner: IssuesPRsFixture.repo, path: IssuesPRsFixture.root),
                           ForgeRepo(nameWithOwner: "acme/web", path: "/Users/dev/web")])
        }
        return hosts
    }

    static func issue(_ app: MobileApp) async {
        let store = ForgeStore.of(app.hosts)
        await IssuesPRsFixture.showList(app, kind: .issue)
        guard let first = store.repos.first, let other = store.repos.last, first.id != other.id else {
            return FixtureCheck.check(false, "the host serves two repositories")
        }
        func reopen(listing repo: ForgeRepoChoice) async {
            app.navigator.forgeWindow.composingIssue = false
            try? await Task.sleep(for: .seconds(1))
            store.repoID = repo.id
            app.navigator.forgeWindow.composeIssue(in: store)
            try? await Task.sleep(for: .seconds(2))
        }
        await reopen(listing: first)
        await enter("Totals drift by a cent", into: "the issue")
        await reopen(listing: other)
        FixtureCheck.check(holds("Totals drift by a cent") && store.issueDraft.repoID == first.id,
              "swiped away and reopened, the issue keeps its repository")
        store.issueDraft.text = ""
        await reopen(listing: other)
        FixtureCheck.check(store.issueDraft.repoID == other.id, "an issue with nothing written takes the list's repository")
    }

    private static func focusMidDraft(_ app: MobileApp, thread: AgentRef) async {
        app.threads.store(for: thread).draft = draft
        await FixtureCheck.wait("the composer's draft", seconds: 20) { FollowFixture.composerField()?.text == draft }
        FollowFixture.focusComposer()
        try? await Task.sleep(for: .seconds(1))
        FollowFixture.composerField()?.selectedRange = caret
        try? await Task.sleep(for: .seconds(1))
    }

    private static func checkKeyboard(_ when: String) {
        let field = FollowFixture.composerField()
        FixtureCheck.check(field?.isFirstResponder == true, "\(when), the composer keeps the keyboard")
        FixtureCheck.check(field?.selectedRange == caret, "\(when), the caret stays mid-draft")
    }

    static func keyboard(_ app: MobileApp, thread: AgentRef) async {
        await focusMidDraft(app, thread: thread)
        guard await shutAndOpen(app, each: { checkKeyboard($0) }) else { return }
        // Put away, it stays away.
        FollowFixture.composerField()?.resignFirstResponder()
        try? await Task.sleep(for: .seconds(1))
        await shutAndOpen(app) { FixtureCheck.check(FollowFixture.composerField()?.isFirstResponder != true, "\($0), no keyboard uninvited") }
    }

    static func laptop(_ app: MobileApp, thread: AgentRef) async {
        let navigator = app.navigator
        guard navigator.layout == .pad else { return FixtureCheck.check(true, "not run, this needs the open Duo (-f open -r landscape)") }
        await focusMidDraft(app, thread: thread)
        let flat = FollowFixture.composerField()
        guard await pose("book", until: { navigator.sidePane.arranged == thread }) else { return }
        await keepsKeyboard("in the laptop pose", from: flat)
        // Each way builds the thread again, and which of the composers it mounts stays is a race, so more than one round.
        for round in 1...4 {
            let arranged = FollowFixture.composerField()
            navigator.sidePane.arranged = nil
            await keepsKeyboard("after Back \(round)", from: arranged)
            let split = FollowFixture.composerField()
            navigator.arrangeLaptop()
            await keepsKeyboard("arranged again \(round)", from: split)
        }
    }

    /// Waits for the field built in `old`'s place to take the keyboard, then checks that it still has it past `focusReleaseDelay`.
    private static func keepsKeyboard(_ when: String, from old: UITextView?) async {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if let field = FollowFixture.composerField(), field !== old, field.isFirstResponder { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        try? await Task.sleep(for: MobileNavigator.focusReleaseDelay * 2)
        FixtureCheck.check(FollowFixture.composerField() !== old, "\(when), the composer is built again")
        checkKeyboard(when)
    }
}
