import AppKit
import SwiftUI
import ShepherdUI
import ShepherdProtocol
import ShepherdRemote
import ShepherdCore
import ShepherdViews

// MARK: Dock

/// A question in the composer's place (the question dock): pi's own (select, confirm, input,
/// editor), drawn by `SHQuestionDock` from its shared presentation (`NativeQuestionPrompt`). A
/// subagent's never is: it asks its parent. It keeps the person's picks while it waits, answers
/// (or skips, `.skip`) through `answer`, and takes the dock's keys (1–9, ↩, Esc) while its thread
/// has the keyboard. A picture opens full screen over the window (`QuestionFullScreenHost`); the dock
/// stays as it is under it.
struct QuestionDock: View {
    let prompt: NativeQuestionPrompt
    /// Questions waiting; the eyebrow says "1 of N".
    var count = 1
    /// The host takes answers.
    let enabled: Bool
    /// Folded to its line.
    let hidden: Bool
    /// The thread has the keyboard: the dock takes its keys, and an open question its field.
    let focused: Bool
    /// The thread is on screen; a full screen picture leaves with it.
    var active = true
    /// The host's sharper drawing of an option's picture, for the full screen; nil keeps the dock's.
    var preview: (NativeQuestionOption) async -> CGImage? = { _ in nil }
    /// Arrived by Next or Previous Needing You (`ThreadInput.landsInQuestion`): once focused, the dock shows with its first
    /// option picked, so ↩ answers it; `landed` then clears the request.
    var landing = false
    var landed: () -> Void = {}
    let answer: (NativeQuestionAnswer) -> Void
    let setHidden: (Bool) -> Void
    @State private var selection: SHQuestionDockSelection
    @FocusState private var field: SHQuestionDockField?
    @State private var keys = QuestionKeyMonitor()
    /// The recommended option a picture question opened with, until the person picks (`NativeQuestionPicks.settling`).
    @State private var preselected: Int?
    /// The options' pictures (AskPics), fetched like the thread's images.
    @State private var pictures = NativeQuestionPictures()
    @Environment(\.threadImages) private var images
    @Environment(\.designReferences) private var references
    @Environment(\.questionFullScreen) private var fullScreen
    /// The full screen picture this dock opened, while it is up: the window's keys are its.
    @State private var presented: QuestionFullScreenState?
    /// Where the dock is now, for what runs after full screen closes.
    @State private var place = QuestionDockPlace()

    /// `picks`: what is already picked and typed (previews); else nothing, and an open
    /// question's prefill.
    /// `looking`: the option looked at closer (previews); `pictures`: pictures already held (previews).
    init(prompt: NativeQuestionPrompt, count: Int = 1, enabled: Bool, hidden: Bool, focused: Bool, active: Bool = true,
         landing: Bool = false, landed: @escaping () -> Void = {}, picks: NativeQuestionPicks? = nil,
         looking: Int? = nil, pictures: NativeQuestionPictures? = nil,
         preview: @escaping (NativeQuestionOption) async -> CGImage? = { _ in nil },
         answer: @escaping (NativeQuestionAnswer) -> Void, setHidden: @escaping (Bool) -> Void) {
        self.prompt = prompt
        self.count = prompt.questionCount(visible: count)
        self.enabled = enabled
        self.hidden = hidden
        self.focused = focused
        self.active = active
        self.preview = preview
        self.landing = landing
        self.landed = landed
        self.answer = answer
        self.setHidden = setHidden
        let picks = picks ?? NativeQuestionPicks(prompt)
        _selection = State(initialValue: SHQuestionDockSelection(picked: picks.picked, text: picks.text, looking: looking,
                                                                 several: picks.several))
        _preselected = State(initialValue: picks.picked)
        if let pictures { _pictures = State(initialValue: pictures) }
    }

    var body: some View {
        let hints = KeybindingsStore.shared.questionKeys
        // One container, not a Group: what follows attaches once, not to each branch, so
        // hiding and showing keep the key monitor watching.
        ZStack(alignment: .bottom) {
            if hidden {
                SHQuestionDockHidden(question: prompt.foldedQuestion, keys: hints) { setHidden(false) }
                    .shTransition(.content)
            } else {
                // A question that cannot be answered here says why, and its answers stand down.
                SHQuestionDock(Self.content(prompt, count: count, pictures: pictures), selection: $selection, focus: $field,
                               enabled: enabled && prompt.blocked == nil,
                               answerEnabled: enabled && prompt.answer(Self.picks(selection)) != nil, keys: hints,
                               pictures: drawnQuestionPictures(prompt, pictures), openBoard: references.map { references in
                                   { number in Self.board(prompt, number).map(references.io.open) }
                               },
                               fullScreen: fullScreen.map { center in { openFullScreen($0, in: center) } },
                               source: prompt.leadDecision.map {
                                   SHQuestionSource(work: $0.address.work, title: $0.workTitle, workerID: $0.workerID.rawValue)
                               },
                               answer: { send($0) }, skip: { if enabled { answer(.skip) } }, hide: { setHidden(true) })
                    .shTransition(.content)
            }
        }
        .task(id: prompt.options.compactMap(\.picture?.imageID)) { pictures.load(prompt, from: images) }
        // A pick the person made is theirs; a question whose pictures all failed drops the one it opened with.
        .onChange(of: selection.picked) { _, picked in if picked != preselected { preselected = nil } }
        .onChange(of: prompt.hasPictures) {
            let settled = NativeQuestionPicks.settling(Self.picks(selection), preselected: preselected, prompt: prompt)
            if settled.picked != selection.picked { selection.picked = settled.picked; selection.looking = nil }
            if !prompt.hasPictures { preselected = nil }
        }
        .background { QuestionKeyReader(monitor: keys) }
        // The monitor reads the dock as it is when a key comes: its picks and focus through
        // their storage, the rest as the last render that changed them has them (a question
        // keeps its id while an external editor opens and closes over it).
        .onChange(of: KeyInputs(prompt: prompt, focused: focused, hidden: hidden, enabled: enabled, covered: presented != nil),
                  initial: true) { _, inputs in
            keys.perform = { key, editing in
                perform(inputs.prompt.action(for: key, picks: Self.picks(selection), hidden: inputs.hidden, editing: editing,
                                             enabled: inputs.enabled))
            }
            keys.editing = { [field = $field] in field.wrappedValue != nil }
            keys.watch(inputs.focused && !inputs.covered)
            if inputs.hidden { field = nil }
        }
        .onChange(of: [focused, active, hidden], initial: true) {
            place.holdsKeyboard = focused && active && !hidden
        }
        // The full screen picture follows the question, and goes when the dock or its thread does.
        .onChange(of: prompt) { _, prompt in
            presented?.prompt = prompt
            if !prompt.hasPictures { closeFullScreen() }
        }
        .onChange(of: focused) { was, now in if was && !now { closeFullScreen() } }
        .onChange(of: active) { _, active in if !active { closeFullScreen() } }
        .onChange(of: hidden) { _, hidden in if hidden { closeFullScreen() } }
        // An open question is its field: it takes the keyboard as the composer's field would,
        // once any deferred AppKit focus release (the composer's field leaving) has finished.
        .task(id: FieldClaim(open: focused && enabled && !hidden && prompt.kind == .open && prompt.blocked == nil)) {
            guard focused && enabled && !hidden && prompt.kind == .open && prompt.blocked == nil else { return }
            // A claim made before the field is in the window is dropped: ask again for a few
            // turns until it holds.
            for _ in 0..<Self.fieldClaimTurns {
                await Task.yield()
                guard !Task.isCancelled else { return }
                if field == .text { return }
                field = .text
            }
        }
        .onChange(of: focused && landing, initial: true) { _, land in
            guard land else { return }
            landed()
            if hidden { setHidden(false) }
            // An open question's field claims the keyboard itself (`FieldClaim`).
            guard prompt.kind != .open else { return }
            // Where several can be picked, ↩ waits for the person's own.
            if selection.picked == nil, prompt.multiple == nil { selection.picked = prompt.options.first?.number }
        }
        .onAppear { place.gone = false }
        .onDisappear {
            place.gone = true
            closeFullScreen()
            keys.watch(false)
            pictures.cancel()
        }
    }

    static let fieldClaimTurns = 8

    private struct FieldClaim: Equatable {
        var open: Bool
    }

    private struct KeyInputs: Equatable {
        var prompt: NativeQuestionPrompt
        var focused: Bool
        var hidden: Bool
        var enabled: Bool
        var covered: Bool
    }

    /// Shows option `number`'s picture over the window. The keyboard leaves the dock's field and comes back
    /// to where it was, if the dock still has its place and nothing else has taken the keyboard; the pick,
    /// the words and the transcript's place are untouched.
    private func openFullScreen(_ number: Int, in center: QuestionFullScreenCenter) {
        guard presented == nil else { return }
        let window = keys.window
        let responder = window?.firstResponder
        let held = field
        field = nil
        window?.makeFirstResponder(nil)
        let picking: ((Int) -> Void)? = enabled && prompt.blocked == nil ? { [selection = $selection] number in
            var next = selection.wrappedValue
            next.picked = number
            // The closer look shows its pick.
            if next.looking != nil { next.looking = number }
            selection.wrappedValue = next
        } : nil
        let state = QuestionFullScreenState(
            prompt: prompt, pictures: pictures, looking: number, picked: selection.picked, fetch: preview, pick: picking,
            closed: { [presented = $presented, field = $field, place, weak window, weak responder] in
                presented.wrappedValue = nil
                Task { @MainActor in
                    // Asked as it runs: a switch of thread, pane or question may have come since.
                    guard place.holdsKeyboard, !place.gone, let window, Self.nobodyHasKeyboard(window) else { return }
                    if let held { return field.wrappedValue = held }
                    // A field editor is gone with its field; anything else takes the keyboard back.
                    if let view = responder as? NSView, view.window === window, !((view as? NSText)?.isFieldEditor ?? false) {
                        window.makeFirstResponder(view)
                    }
                }
            })
        presented = state
        center.present(state)
    }

    /// The window itself holds the keyboard when no view does.
    private static func nobodyHasKeyboard(_ window: NSWindow) -> Bool {
        let current = window.firstResponder
        return current == nil || current === window || current === window.contentView
    }

    private func closeFullScreen() {
        if let presented { fullScreen?.close(presented) }
    }

    /// Does what a key's action says; false for a key that is not the dock's.
    private func perform(_ action: NativeQuestionKeyAction) -> Bool {
        switch action {
        case .pick(let number):
            selection.picked = number
            // Looking closer, the picked option is the one shown.
            if selection.looking != nil { selection.looking = number }
        case .toggle(let number):
            selection.several = prompt.toggled(number, in: Self.picks(selection)).several
        case .pickAndAnswer(let number):
            selection.picked = number
            send(selection)
        case .type:
            field = .text
        case .answer:
            send(selection)
        case .hide:
            field = nil
            setHidden(true)
        case .show:
            setHidden(false)
        case .pass:
            return false
        }
        return true
    }

    private func send(_ selection: SHQuestionDockSelection) {
        guard enabled, let answer = prompt.answer(Self.picks(selection)) else { return }
        self.answer(answer)
    }

    static func picks(_ selection: SHQuestionDockSelection) -> NativeQuestionPicks {
        NativeQuestionPicks(picked: selection.picked, text: selection.text, several: selection.several)
    }

    /// The board option `number`'s picture was drawn from, for Open whole board.
    static func board(_ prompt: NativeQuestionPrompt, _ number: Int) -> DesignReference? {
        guard let picture = prompt.options.first(where: { $0.number == number })?.picture, let design = picture.design,
              let board = picture.board.flatMap(DesignPath.init) else { return nil }
        return DesignReference(designID: DesignID(rawValue: design), board: board)
    }

    /// What the dock draws for `prompt`. `pictures`: the options' pictures so far (one that could not be had
    /// leaves its option without one).
    static func content(_ prompt: NativeQuestionPrompt, count: Int = 1, pictures: NativeQuestionPictures? = nil) -> SHQuestionDockContent {
        let kind: SHQuestionDockKind = switch prompt.kind {
        case .choice: .choice
        case .yesNo: .yesNo
        case .open: .open
        }
        return SHQuestionDockContent(
            count: count, question: prompt.question, details: prompt.details, message: prompt.message, kind: kind,
            options: prompt.options.map { option in
                SHQuestionDockOption(number: option.number, title: option.title, detail: option.detail, recommended: option.recommended,
                                     hasPicture: option.picture != nil && (pictures.map { $0.picture(option) != nil } ?? true),
                                     opensBoard: option.picture?.design != nil && option.picture?.board != nil)
            },
            placeholder: prompt.placeholder, multiline: prompt.multiline,
            notice: prompt.notice, showsAnswer: prompt.showsAnswer,
            allowsText: prompt.allowsText,
            maximumPicks: prompt.multiple.map { $0.maximum ?? prompt.options.count })
    }
}

/// Whether the dock's thread and pane still have the keyboard, and the dock is still there. One per dock, and a
/// dock is one question's, so a new question has its own.
@MainActor
final class QuestionDockPlace {
    var holdsKeyboard = false
    var gone = false
}

// MARK: Keys

/// Takes the dock's keys (1–9 pick, ↩ answers, Esc hides or shows) in its window while its
/// thread has the keyboard, ahead of anything else: never with ⌘, ⌃ or ⌥ held (⌘1–9 still
/// select agents, ⇧↩ still breaks a line), and never from a text field outside the dock (the
/// palette's search, a sheet's). Tests hand it events directly.
@MainActor
final class QuestionKeyMonitor {
    weak var window: NSWindow?
    /// Whether one of the dock's own fields has the keyboard (numbers then type).
    var editing: () -> Bool = { false }
    /// Does what the key does; false leaves it to the window.
    var perform: (NativeQuestionKey, _ editing: Bool) -> Bool = { _, _ in false }
    private var monitor: Any?

    func watch(_ on: Bool) {
        if on, monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                let taken = MainActor.assumeIsolated { self?.handle(event) == true }
                return taken ? nil : event
            }
        } else if !on, let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    var watching: Bool { monitor != nil }

    @discardableResult
    func handle(_ event: NSEvent) -> Bool {
        guard let window, event.window === window, let key = Self.key(event) else { return false }
        let editing = editing()
        // Another text field (the palette's search, a sheet's) keeps its keys; a terminal pane
        // with the keyboard is not the thread's (`focused` goes false).
        if !editing, window.firstResponder is NSText { return false }
        return perform(key, editing)
    }

    /// The dock's key for `event`, if it is one: a plain 1–9, ↩ (or Enter), or Esc.
    static func key(_ event: NSEvent) -> NativeQuestionKey? {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard modifiers.isEmpty else { return nil }
        switch event.keyCode {
        case 36, 76: return .answer
        case 53: return .escape
        default:
            guard let characters = event.charactersIgnoringModifiers, characters.count == 1,
                  let digit = Int(characters), (1...9).contains(digit) else { return nil }
            return .number(digit)
        }
    }

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
    }
}

/// Tells the key monitor which window the dock is in.
struct QuestionKeyReader: NSViewRepresentable {
    let monitor: QuestionKeyMonitor

    final class Reader: NSView {
        weak var monitor: QuestionKeyMonitor?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { monitor?.window = window }
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> Reader {
        let reader = Reader()
        reader.monitor = monitor
        return reader
    }

    func updateNSView(_ reader: Reader, context: Context) {
        reader.monitor = monitor
        if let window = reader.window { monitor.window = window }
    }
}
