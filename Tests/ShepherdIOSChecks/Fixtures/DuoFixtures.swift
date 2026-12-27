import AVFoundation
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSpeech
import ShepherdUI
import UIKit

// iPhone Duo's side pane and laptop pose (DuoOpenSidePane, DuoSidePaneTabs, DuoClosedThreadMenu, DuoLaptop, DuoLaptopOpen). Run them
// posed (`run-simulator.sh -f`): `duo-subagents` and `duo-terminal` open (the pane's tabs), `duo-unfold` closed (it unfolds itself),
// `duo-laptop`, `duo-laptop-changes` and `duo-laptop-diff` book held in landscape (the inner display upright, the fold across: the
// laptop pose).
extension FixtureCatalog {
    static var duo: [FixtureScreen] {
        let review = FixtureData.ref(FixtureData.preview)
        let live = SubagentFixtures.ref(SubagentFixtures.restyle)
        return [
            FixtureScreen(name: "duo-subagents", hosts: SubagentFixtures.hosts(), routes: [.thread(live), .subagents(.list(live))]),
            FixtureScreen(name: "duo-subagent-run", hosts: SubagentFixtures.hosts(),
                          routes: [.thread(live), .subagents(.run(live, runID: SubagentFixtures.worker))]),
            FixtureScreen(name: "duo-terminal", hosts: TerminalFixture.hosts(), routes: [.thread(review)],
                          prepare: { app in await TerminalFixture.show(review, in: app) }),
            FixtureScreen(name: "duo-files", hosts: DuoFixtures.reviewHostsWithFiles(), routes: [.thread(review), .sidePane(.files(review))]),
            // The side pane opened over the thread: beside it where the window has room for both, else over its column. Posed open
            // and held upright (`-f open -r landscape`) it covers, and the composer it covers gives up the keyboard; held wide
            // (`-f open`) it sits beside and the composer keeps it. The same goes for dictation listening and the find field.
            FixtureScreen(name: "duo-pane-column", hosts: ReviewFixture.hosts(), routes: [.thread(review)],
                          prepare: { app in await DuoFixtures.paneColumn(app) },
                          setup: { DictationFixture.on(.installed(bytes: ParakeetModel.downloadBytes)) }),
            // Open and held wide (`-f open`) with the sidebar hidden, folded like a book and laid flat again: the sidebar comes back
            // for the fold and hides again after it. Folded once more, shut and reopened, the sidebar stays out.
            FixtureScreen(name: "duo-book-sidebar", hosts: ReviewFixture.hosts(), routes: [.thread(review)],
                          prepare: { app in await DuoFixtures.bookSidebar(app) }),
            // Held like a book (`-f book`), ⌘K shows the results alone (DuoBookSearch): no preview is built. Laid flat the
            // preview is back, and held like a book again it goes, which is what the shot shows.
            FixtureScreen(name: "duo-book-palette", hosts: ResizeFixtures.acme(SearchFixtures.hosts()), routes: [.thread(review)],
                          prepare: { app in await DuoFixtures.bookPalette(app, thread: review) }),
            // Closed on Subagents, then unfolded: the pushed screen becomes the open pane's tab beside the thread.
            FixtureScreen(name: "duo-unfold", hosts: SubagentFixtures.hosts(), routes: [.thread(live), .subagents(.list(live))],
                          prepare: { app in await DuoFixtures.unfold(app, thread: live) }),
            // The side pane opened and closed ten times over a thread whose newest reply is 24 KB: the transcript lands on its
            // tail after each, few times, and draws (ios-duo-1). Posed open on the Duo, or landscape on an iPad.
            FixtureScreen(name: "duo-pane-long-reply", hosts: TailFixture.hosts(), routes: [.thread(review)], prepare: TailFixture.togglePane),
            // Laptop pose: the arrangement, a draft in its composer; then laid flat, the same thread and draft, its composer a card.
            FixtureScreen(name: "duo-laptop", hosts: ReviewFixture.hosts(), routes: [.thread(review)],
                          prepare: { app in await DuoFixtures.laptop(app, thread: review, flatten: false) }),
            FixtureScreen(name: "duo-laptop-open", hosts: ReviewFixture.hosts(), routes: [.thread(review)],
                          prepare: { app in await DuoFixtures.laptop(app, thread: review, flatten: true) }),
            // Laptop pose (`-f book -r landscape`) with Changes chosen in the switch (DuoLaptopChanges), and with a file open there,
            // one of its lines tapped (DuoLaptopChangesDiff).
            FixtureScreen(name: "duo-laptop-changes", hosts: ReviewFixture.hosts(), routes: [.thread(review)],
                          prepare: { app in await DuoFixtures.laptopChanges(app, thread: review, openFile: false) }),
            FixtureScreen(name: "duo-laptop-diff", hosts: ReviewFixture.hosts(), routes: [.thread(review)],
                          prepare: { app in await DuoFixtures.laptopChanges(app, thread: review, openFile: true) }),
            // Laptop pose (`-f book -r landscape`) with Files open over the terminal, then turned to hold it like a book: the split
            // view is back. Turned again, the thread is arranged again, its draft, Terminal and Files kept.
            FixtureScreen(name: "duo-laptop-book", hosts: DuoFixtures.reviewHostsWithFiles(), routes: [.thread(review)],
                          prepare: { app in await DuoFixtures.laptopToBook(app, thread: review) }),
            // Laptop pose (`-f book -r landscape`) with a long question, then its field focused: the card scrolls inside the
            // lower half and Answer stays under it. The keyboard then takes that half, and the whole card, its field and Answer are
            // above it. Needs the simulator's software keyboard.
            FixtureScreen(name: "duo-laptop-question", hosts: ThreadFixtures.hosts(dock: ThreadFixtures.longChoice()),
                          routes: [.thread(FixtureData.ref(FixtureData.dock))],
                          prepare: { app in await DuoFixtures.laptopQuestion(app, thread: FixtureData.ref(FixtureData.dock)) }),
        ] + PoseDraftFixtures.screens
    }
}

@MainActor
enum DuoFixtures {
    /// The review fixture's host, also answering files.v1 with the Files fixture's tree.
    static func reviewHostsWithFiles() -> [FixtureHostData] {
        var hosts = ReviewFixture.hosts()
        let review = hosts[0].reply
        let files = FilesFixture.hosts()[0].reply
        hosts[0].reply = { request in files?(request) ?? review?(request) }
        return hosts
    }

    static let draft = "Also render the large size, and keep the Working count when nothing needs you"

    static func paneColumn(_ app: MobileApp) async {
        let navigator = app.navigator
        try? await Task.sleep(for: .seconds(2))
        guard navigator.layout == .pad, let window = ResizeFixtures.window() else {
            return FixtureCheck.report("FIXTURE CHECK ok: no side pane on this layout")
        }
        FollowFixture.focusComposer()
        try? await Task.sleep(for: .seconds(1))
        guard typing(in: ComposerPasteTextView.self) else {
            return FixtureCheck.report("FIXTURE CHECK FAILED: the composer never took the keyboard")
        }
        SHRenderProbe.start()
        navigator.sidePane.isOpen = true
        try? await Task.sleep(for: .seconds(2))
        let counts = SHRenderProbe.stop()
        let covers = window.bounds.width < PadSplitLayout.paneDockThreshold
        let (wanted, other) = covers ? ("sidePane.covers", "sidePane.beside") : ("sidePane.beside", "sidePane.covers")
        let ok = counts[wanted, default: 0] > 0 && counts[other, default: 0] == 0
        FixtureCheck.report("FIXTURE CHECK \(ok ? "ok" : "FAILED"): in a \(Int(window.bounds.width))pt window the pane "
                            + "\(covers ? "covers the thread" : "sits beside the thread") (\(counts[wanted, default: 0]) as wanted, "
                            + "\(counts[other, default: 0]) not)")
        let drops = covers
        // Looked up again: the pill going from one row to two beside the pane builds its field anew.
        FixtureCheck.report("FIXTURE CHECK \(typing(in: ComposerPasteTextView.self) != drops ? "ok" : "FAILED"): the composer "
                            + "\(drops ? "gives up" : "keeps") the keyboard")
        await coveredDictation(app, covers: covers)
        await coveredFind(app, covers: covers)
    }

    /// Dictation listening as the pane opens, set to send when it stops: covered, it stops, its words kept and nothing sent.
    private static func coveredDictation(_ app: MobileApp, covers: Bool) async {
        let navigator = app.navigator
        guard let thread = navigator.padSelection else { return }
        navigator.sidePane.isOpen = false
        try? await Task.sleep(for: .seconds(2))
        let store = app.threads.store(for: thread)
        let key = MobileDictation.key(thread, window: MobileWindowSeed.lone.id)
        MobileDictation.shared.driver.makeEngine = { _ in SilentEngine() }
        MobileDictation.shared.driver.makeMicrophone = { SilentMicrophone() }
        DictationPreferences.shared.settings.whenStopped = .insertAndSend
        store.draft = draft
        var sends = 0
        MobileDictation.shared.driver.toggle(DictationComposer(id: key, read: { store.draft }, write: { store.draft = $0 },
                                                        selection: { nil }, send: { sends += 1 }))
        try? await Task.sleep(for: .seconds(1))
        guard MobileDictation.shared.driver.live(for: key) != nil else {
            return FixtureCheck.report("FIXTURE CHECK FAILED: dictation never started listening")
        }
        navigator.sidePane.isOpen = true
        try? await Task.sleep(for: .seconds(2))
        let listening = MobileDictation.shared.driver.live(for: key) != nil
        let ok = listening != covers && sends == 0 && store.draft == draft
        FixtureCheck.report("FIXTURE CHECK \(ok ? "ok" : "FAILED"): the composer \(covers ? "stops" : "keeps") listening, "
                            + "its words kept and nothing sent (\(sends) sends)")
        MobileDictation.shared.driver.cancel()
    }

    /// The find field open as the pane opens, then asked for again: covered, it neither keeps nor takes the keyboard.
    private static func coveredFind(_ app: MobileApp, covers: Bool) async {
        let navigator = app.navigator
        guard let thread = navigator.padSelection else { return }
        navigator.sidePane.isOpen = false
        try? await Task.sleep(for: .seconds(2))
        let find = navigator.composerPresentation.state(for: thread).threadFind
        find.open()
        try? await Task.sleep(for: .seconds(1))
        guard typingField() else { return FixtureCheck.report("FIXTURE CHECK FAILED: the find field never took the keyboard") }
        navigator.sidePane.isOpen = true
        try? await Task.sleep(for: .seconds(2))
        let kept = typingField()
        find.open()
        try? await Task.sleep(for: .seconds(1))
        let took = typingField()
        FixtureCheck.report("FIXTURE CHECK \(kept != covers && took != covers ? "ok" : "FAILED"): the find field "
                            + "\(covers ? "has no" : "keeps the") keyboard")
        find.close()
    }

    /// Whether a one-line field, the find bar's here, has the keyboard.
    private static func typingField() -> Bool { typing(in: UITextField.self) }

    /// Whether a field of `kind` on screen has the keyboard.
    private static func typing(in kind: UIView.Type) -> Bool {
        func holds(_ view: UIView) -> Bool {
            (view.isKind(of: kind) && view.isFirstResponder) || view.subviews.contains(where: holds)
        }
        return UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).contains(where: holds)
    }

    static func bookSidebar(_ app: MobileApp) async {
        let navigator = app.navigator
        try? await Task.sleep(for: .seconds(2))
        guard navigator.layout == .pad, navigator.hingeClosed == false, !navigator.padFolded,
              let window = ResizeFixtures.window(), window.bounds.width > window.bounds.height else {
            return FixtureCheck.report("FIXTURE CHECK ok: not an iPhone Duo open and held wide")
        }
        navigator.padColumns = .detailOnly
        try? await Task.sleep(for: .seconds(1))
        print("FIXTURE POSE book")
        fflush(stdout)
        await FixtureCheck.wait("the book pose's fold", seconds: 20) { navigator.padFolded }
        try? await Task.sleep(for: .seconds(1))
        FixtureCheck.report("FIXTURE CHECK \(navigator.padColumns == .all ? "ok" : "FAILED"): half folded, the hidden sidebar comes back")
        print("FIXTURE POSE open")
        fflush(stdout)
        await FixtureCheck.wait("the flat display", seconds: 20) { !navigator.padFolded }
        try? await Task.sleep(for: .seconds(1))
        FixtureCheck.report("FIXTURE CHECK \(navigator.padColumns == .detailOnly ? "ok" : "FAILED"): laid flat, the sidebar hides again")
        print("FIXTURE POSE book")
        fflush(stdout)
        await FixtureCheck.wait("the book pose's fold again", seconds: 20) { navigator.padFolded && navigator.padColumns == .all }
        print("FIXTURE POSE closed")
        fflush(stdout)
        await FixtureCheck.wait("the outer display's layout", seconds: 20) { navigator.layout == .phone }
        try? await Task.sleep(for: .seconds(1))
        print("FIXTURE POSE open")
        fflush(stdout)
        await FixtureCheck.wait("the inner display's layout", seconds: 20) { navigator.layout == .pad && !navigator.padFolded }
        try? await Task.sleep(for: .seconds(2))
        FixtureCheck.report("FIXTURE CHECK \(navigator.padColumns == .all ? "ok" : "FAILED"): shut while folded and reopened, the sidebar stays")
    }

    static func bookPalette(_ app: MobileApp, thread: AgentRef) async {
        let navigator = app.navigator
        try? await Task.sleep(for: .seconds(2))
        let book = navigator.hingeClosed == false && navigator.padFolded
        SHRenderProbe.start()
        defer { SHRenderProbe.stop() }
        if navigator.layout == .pad {
            navigator.present(.search(.palette(query: "review")))
        } else {
            navigator.open(.search(.search(query: "review")))
        }
        try? await Task.sleep(for: .seconds(3))
        guard book else {
            return FixtureCheck.report("FIXTURE CHECK ok: not an iPhone Duo held like a book")
        }
        let alone = SHRenderProbe.count("palette.preview") == 0
        FixtureCheck.report("FIXTURE CHECK \(alone ? "ok" : "FAILED"): held like a book, the palette shows the results alone")
        print("FIXTURE POSE open")
        fflush(stdout)
        await FixtureCheck.wait("the flat display", seconds: 20) { !navigator.padFolded }
        try? await Task.sleep(for: .seconds(2))
        let previews = SHRenderProbe.count("palette.preview") > 0
        FixtureCheck.report("FIXTURE CHECK \(previews ? "ok" : "FAILED"): laid flat, the preview is beside the results")
        print("FIXTURE POSE book")
        fflush(stdout)
        await FixtureCheck.wait("the book pose's fold again", seconds: 20) { navigator.padFolded }
        try? await Task.sleep(for: .seconds(2))
    }

    static func laptopToBook(_ app: MobileApp, thread: AgentRef) async {
        let navigator = app.navigator
        await FixtureCheck.wait("the laptop arrangement", seconds: 20) { navigator.sidePane.arranged == thread }
        app.threads.store(for: thread).draft = draft
        let files = MobileRoute.paneScreen(.files, thread: thread)
        navigator.open(.paneScreen(.terminal, thread: thread))
        navigator.open(files)
        try? await Task.sleep(for: .seconds(1))
        print("FIXTURE POSE book portrait")
        fflush(stdout)
        await FixtureCheck.wait("the book pose's fold", seconds: 20) { navigator.padFolded }
        try? await Task.sleep(for: .seconds(1))
        let ended = navigator.sidePane.arranged == nil && navigator.padSelection == thread
        FixtureCheck.report("FIXTURE CHECK \(ended ? "ok" : "FAILED"): held like a book, the split view is back on the thread")
        print("FIXTURE POSE book landscapeLeft")
        fflush(stdout)
        await FixtureCheck.wait("the laptop arrangement again", seconds: 20) { navigator.sidePane.arranged == thread }
        try? await Task.sleep(for: .seconds(1))
        let kept = app.threads.store(for: thread).draft == draft
        FixtureCheck.report("FIXTURE CHECK \(kept ? "ok" : "FAILED"): turned back, the thread is arranged again with its draft")
        let same = navigator.padPath == [files] && navigator.sidePane.arrangedTab == .terminal
        FixtureCheck.report("FIXTURE CHECK \(same ? "ok" : "FAILED"): with Files over its terminal again")
    }

    static func laptopChanges(_ app: MobileApp, thread: AgentRef, openFile: Bool) async {
        let navigator = app.navigator
        await FixtureCheck.wait("the laptop arrangement", seconds: 20) { navigator.sidePane.arranged == thread }
        navigator.open(.paneScreen(.changes, thread: thread))
        let store = ReviewStores.shared.store(for: thread)
        await ReviewFixture.loaded(store)
        let chosen = navigator.showsArrangedChanges(thread) && navigator.padPath.isEmpty
        FixtureCheck.report("FIXTURE CHECK \(chosen ? "ok" : "FAILED"): Changes is picked in the switch, nothing pushed")
        guard openFile else { return }
        guard let entry = store.entry(matching: ReviewFixture.fleet) else {
            return FixtureCheck.report("FIXTURE CHECK FAILED: the review has no \(ReviewFixture.fleet)")
        }
        navigator.open(.review(.diff(thread, path: entry.path)))
        await ReviewFixture.until { store.diff(entry.id) != nil }
        let shown = navigator.sidePane.arrangedDiff == entry.path && navigator.padPath.isEmpty
        FixtureCheck.report("FIXTURE CHECK \(shown ? "ok" : "FAILED"): the file's diff is above the fold, nothing pushed")
        if let line = store.diff(entry.id)?.hunks.lazy.flatMap(\.lines).first(where: { $0.kind == .added }) {
            store.select(fileID: entry.id, lineID: line.id)
        }
    }

    static func laptopQuestion(_ app: MobileApp, thread: AgentRef) async {
        let navigator = app.navigator
        await FixtureCheck.wait("the laptop arrangement", seconds: 20) { navigator.sidePane.arranged == thread }
        await FixtureCheck.wait("the question", seconds: 20) { !app.threads.store(for: thread).dialogs.isEmpty }
        try? await Task.sleep(for: .seconds(2))
        fits("the long question")
        // The own-answer field grows downwards, so UIKit backs it with a text view.
        guard let field = FollowFixture.composerField() else {
            return FixtureCheck.report("FIXTURE CHECK FAILED: the question has no answer field")
        }
        SidebarAutomationsCheck.enableAccessibility()
        let keyboard = FollowFixture.KeyboardFrame()
        field.becomeFirstResponder()
        // iOS raises the keyboard at its usual height, then to the fold: what counts is where everything rests, unmoved for a second.
        var typing = LaptopTyping(field: field, keyboard: keyboard.top)
        var rests = 0
        let deadline = Date().addingTimeInterval(20)
        while rests < 10, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(100))
            let now = LaptopTyping(field: field, keyboard: keyboard.top)
            rests = now.usable && now == typing ? rests + 1 : 0
            typing = now
        }
        FixtureCheck.report("FIXTURE CHECK \(rests >= 10 ? "ok" : "FAILED"): its field focused, the whole question is above the keyboard (\(typing))")
    }

    /// Where the question is while its own-answer field has the keyboard, in the window (full screen here).
    private struct LaptopTyping: Equatable, CustomStringConvertible {
        let focused: Bool
        /// The foot of the bars over the thread, and the keyboard's top edge.
        let top: CGFloat, keyboard: CGFloat?
        /// The card, its Answer button, the focused field and the scrolling part that shows it.
        let card: CGRect?, answer: CGRect?, field: CGRect, viewport: CGRect?

        @MainActor init(field: UITextView, keyboard: CGFloat?) {
            func frame(_ view: UIView) -> CGRect { view.convert(view.bounds, to: nil) }
            let owner = sequence(first: field as UIResponder, next: \.next).lazy.compactMap { $0 as? UIViewController }.first?.view
            let elements = SidebarAutomationsCheck.all
            focused = field.isFirstResponder
            top = owner.map { frame($0).minY + $0.safeAreaInsets.top } ?? 0
            self.keyboard = keyboard
            card = elements.first { $0.accessibilityLabel?.hasPrefix("Question: ") == true }?.accessibilityFrame
            answer = elements.first { $0.accessibilityLabel == "Answer" && $0.accessibilityTraits.contains(.button) }?.accessibilityFrame
            self.field = frame(field)
            viewport = sequence(first: field.superview, next: { $0?.superview }).lazy.compactMap { $0 as? UIScrollView }.first.map(frame)
        }

        /// Everything the person needs is between the bars and the keyboard: the card, in it the field, scrolled into view, over Answer.
        var usable: Bool {
            guard focused, let keyboard, let card, let answer, let viewport else { return false }
            func holds(_ outer: CGRect, _ inner: CGRect) -> Bool {
                inner.height > 0 && inner.minY >= outer.minY - 1 && inner.maxY <= outer.maxY + 1
            }
            return card.minY >= top - 1 && card.maxY <= keyboard + 1 && holds(card, viewport) && holds(viewport, field)
                && holds(card, answer) && answer.minY >= field.maxY - 1
        }

        var description: String {
            func span(_ rect: CGRect?) -> String { rect.map { "\(Int($0.minY)) to \(Int($0.maxY))" } ?? "missing" }
            return "bars to \(Int(top)), card \(span(card)), field \(span(field)) in \(span(viewport)), Answer \(span(answer)), "
                + "keyboard from \(keyboard.map { "\(Int($0))" } ?? "nowhere")\(focused ? "" : ", not focused")"
        }
    }

    private static func fits(_ state: String) {
        let composer = ArrangementFit.composer, room = ArrangementFit.room ?? 0
        let ok = room > 0 && composer <= room + 1
        FixtureCheck.report("FIXTURE CHECK \(ok ? "ok" : "FAILED"): \(state): the composer is \(Int(composer))pt in the \(Int(room))pt under the fold")
    }

    static func unfold(_ app: MobileApp, thread: AgentRef) async {
        let navigator = app.navigator
        FixtureCheck.report("FIXTURE CHECK \(navigator.layout == .phone && navigator.homePath.last == .subagents(.list(thread)) ? "ok" : "FAILED"): closed, Subagents is pushed over the thread")
        print("FIXTURE POSE open")
        fflush(stdout)
        await FixtureCheck.wait("the inner display's layout", seconds: 20) { navigator.layout == .pad }
        let pane = navigator.sidePane
        let shown = navigator.padSelection == thread && navigator.padPath.isEmpty && pane.isOpen && pane.tab == .subagents
        FixtureCheck.report("FIXTURE CHECK \(shown ? "ok" : "FAILED"): unfolded, Subagents is the open pane's tab beside the thread")
    }

    static func laptop(_ app: MobileApp, thread: AgentRef, flatten: Bool) async {
        let navigator = app.navigator
        await FixtureCheck.wait("the laptop arrangement", seconds: 20) { navigator.sidePane.arranged == thread }
        app.threads.store(for: thread).draft = draft
        FixtureCheck.report("FIXTURE CHECK ok: the laptop pose arranges the open thread")
        guard flatten else { return }
        print("FIXTURE POSE open")
        fflush(stdout)
        try? await Task.sleep(for: .seconds(3))
        let kept = navigator.sidePane.arranged == thread && app.threads.store(for: thread).draft == draft
        FixtureCheck.report("FIXTURE CHECK \(kept ? "ok" : "FAILED"): laid flat, the arrangement and its draft stay")
    }
}

/// A microphone that hears nothing, and can be taken away.
@MainActor
final class SilentMicrophone: DictationMicrophone {
    private(set) var listening = false
    private var lost: (@MainActor () -> Void)?
    func requestPermission() async -> Bool { true }
    func start(_ deliver: @escaping @Sendable (AVAudioPCMBuffer, TimeInterval) -> Void) throws { listening = true }
    func stop() { listening = false }
    func onLost(_ lost: @escaping @MainActor () -> Void) { self.lost = lost }
    func lose() { lost?() }
}

/// An engine that makes no words.
final class SilentEngine: SpeechToTextEngine {
    func languages() async -> [SpeechLanguage] { [] }
    func modelState(for locale: Locale) async -> SpeechModelState { .installed }
    func downloadModel(for locale: Locale) async throws {}
    func start(locale: Locale?, vocabulary: [String], heard: @escaping @Sendable (SpeechTranscript) -> Void) async throws {}
    func append(_ buffer: AVAudioPCMBuffer, at time: TimeInterval) {}
    func finish(timed: Bool) async throws -> SpeechResult { SpeechResult(text: "", words: []) }
    func cancel() async {}
}
