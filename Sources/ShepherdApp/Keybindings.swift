import Foundation
import AppKit
import SwiftUI
import ShepherdUI
import ShepherdRemote
import ShepherdSpeech

/// The app shortcuts a user may rebind (`newAgent` keeps its stored name; it opens the New thread
/// page). Fixed chords (⌘1–9 Recents,
/// hold-⌘ badges, ⌘, Settings, ⏎/⎋ in sheets) are deliberately not here:
/// they are structural conventions, not preferences.
enum ShortcutAction: String, CaseIterable, Codable, Identifiable {
    case newAgent, newSpace, renameAgent
    case commandPalette, nextAgent, previousAgent, nextNeedingYou, previousNeedingYou, reviewNext
    case deleteAgent
    /// View ▸ Focus Composer: the keyboard goes to the thread's composer from the sidebar, the
    /// transcript, the side pane or a terminal.
    case focusComposer
    /// The terminal's chords keep the names they were stored under (a saved chord survives):
    /// New Terminal was Split Vertically, Close Terminal was Close Pane, and Next and Previous
    /// Terminal were Focus Next and Previous Pane. Split Horizontally is gone with the splits.
    case newTerminal = "splitVertical"
    case closeTerminal = "closePane"
    case nextTerminal = "focusNextPane"
    case previousTerminal = "focusPreviousPane"
    case toggleSidebar, toggleRightPane, modelPicker, stopAgent, previousTurn, nextTurn, inspectSubagent
    case toggleTerminal, maximizeTerminal
    /// File ▸ Import Claude Design Project… (ImportFileMenu), with the Design tool on.
    case importDesign
    /// File ▸ New Project…, with the Projects experiment on.
    case newProject
    /// Scoped to the composer (like its ↩) and a focused queued message, so it has no menu item:
    /// it sends the other way while pi works (steer ⇄ queue) and steers the focused message.
    case alternateSend
    /// Cycles the focused composer's offered thinking levels without opening a menu.
    case cycleThinkingLevel
    /// Scoped to a design's canvas with a board or element selected (RefImplementMenu): Implement
    /// in a thread… and Copy reference. The canvas holds no composer or terminal, so ⌘↩ here
    /// never meets the composer's alternate send.
    case implementInThread, copyDesignReference
    /// Scoped to a design's canvas while a Jump's toast shows (JumpLanded): Back to where the
    /// canvas was.
    case designJumpBack
    /// View ▸ Jump to a Board…, over a design (⇧⌘P; ⌘P is Go to); ⌘K stays the command palette.
    case designJump
    /// View ▸ Go to…: the command palette in its Go to scope (threads, Projects, Spaces, files).
    case quickOpen
    /// Scoped to a thread's Browser tab while it shows (PaneStates › Keyboard): the address field
    /// (⌘L) and Select an element (⇧⌘C). The Browser and a design's canvas never share a screen,
    /// so ⇧⌘C here never meets the canvas's Copy reference. ⌘T opens a new Browser tab
    /// (BrowserTabs boards).
    case focusAddressBar, selectElement, browserNewTab
    /// Reload (⌘R) with the pointer over the Browser or the keyboard in its page, and Close Tab
    /// (⌘W) with the keyboard in the page. Elsewhere those chords stay Rename and Close Terminal.
    case browserReload, browserCloseTab
    /// Find in Page (⌘F), answered while a Browser page has the keyboard, or its find bar is
    /// open. It shares ⌘F with `findInThread` by routing (see `sharesScope(with:)`), never by
    /// answering the same press.
    case findInBrowser
    case saveProjectFile
    /// Shepherd ▸ Quit and Stop Agents, while the background service runs them (C6): turns the
    /// service off until the next launch, which stops its agents, then quits.
    case quitAndStopAgents
    /// Space ▸ Choose Space…: the New thread page's place menu, while that page shows. The model
    /// picker there answers `modelPicker`, the same Choose Model… a thread's composer answers.
    case chooseSpace
    /// Settings ▸ Experiments ▸ Screen capture: starts a capture from any app, and finishes it.
    /// Answered by the system, not by a window (`CaptureHotkey`): both ⌘ keys by default, or a
    /// chord Carbon registers.
    case screenCapture
    /// Settings ▸ Experiments ▸ Dictation: a key held alone to talk into the composer, double-pressed to keep
    /// listening (`DictationKeyGesture`). One of the right-hand modifiers (`KeyChord.holdKey`), never a chord, so it has
    /// no menu item and nothing in a terminal answers it; only while Shepherd is in front.
    case dictate
    /// Edit ▸ Find…: the find bar over the thread on screen. A focused terminal or Browser page keeps the chord.
    case findInThread
    /// Agent ▸ Stop All Working Threads… (⌥⌘.): every thread whose turn is working, on this Mac
    /// and each connected host, stops through its own Stop (`StopAllWorking`). The per-thread
    /// ⌘. Stop stays as it is.
    case stopAllWorking

    var id: String { rawValue }

    /// The title from the action registry, where every command is defined once. This case's
    /// stored name is the registry id, so a saved chord keeps its meaning when the words move.
    var title: String {
        guard let definition = ActionRegistry.definition(id: rawValue) else {
            fatalError("ShortcutAction \(rawValue) has no registry definition")
        }
        return definition.title
    }

    /// The title in sentence case, for Settings rows ("Show or hide sidebar").
    var sentenceTitle: String { title.prefix(1) + title.dropFirst().lowercased() }

    /// Where a chord is answered (the registry's `ActionScope` cases): everywhere in the app,
    /// only in the composer (and a focused queued message), only on a design's canvas, only
    /// while a thread's Browser shows, in every app (the system hands it to Shepherd before any
    /// window sees it), or anywhere in the window but a focused terminal or Browser page, which
    /// keep it (⌘F, their own find).
    typealias Scope = ActionScope

    var scope: Scope {
        ActionRegistry.definition(id: rawValue)?.scope ?? .app
    }

    /// Only the composer (and a focused queued message) answers it, never a terminal: a custom
    /// chord for it is left to a focused terminal.
    var isComposerScoped: Bool { scope == .composer }

    /// Whether the two can be pressed in the same place, so they can't share a chord: an app-wide
    /// action meets every other; the canvas meets no other scope. The Browser sits beside a
    /// thread's composer, so those two meet. The registry's routed pairs are the exception the
    /// scopes cannot spell: each press goes to exactly one of the two, so they never meet.
    func sharesScope(with other: ShortcutAction) -> Bool {
        if ActionRegistry.routedPairs.contains([rawValue, other.rawValue]) { return false }
        return scope.sharesScope(with: other.scope)
    }

    /// A focused terminal must let it through: the app's own chords, and the Browser's, which
    /// sit beside a thread's terminal panel. Never Find in Thread's: a terminal finds in its own scrollback.
    var reachesPastTerminals: Bool { scope == .app || scope == .browser }

    /// The default chord from the registry. Both ⌘ keys (Screen capture) and a held modifier
    /// alone (Dictation) ride along as their stored key tokens, so they round-trip like any chord.
    var defaultChord: KeyChord {
        guard let spec = ActionRegistry.definition(id: rawValue)?.mac else {
            fatalError("ShortcutAction \(rawValue) has no registry chord")
        }
        return KeyChord(spec)
    }
}

/// Keys the queue answers that cannot be rebound (Queue & steer boards, "Keyboard"). Tooltips read
/// them here rather than spelling a key.
enum FixedChord: String, CaseIterable, Identifiable {
    /// ↑ in an empty composer.
    case editLastQueued
    /// ⌥↑ and ⌥↓ on a focused queued message.
    case moveQueued
    /// ⌫ on a focused queued message.
    case deleteQueued
    /// Esc in the composer (or on a focused queued message) while pi works, when nothing else
    /// takes it.
    case stopFromComposer

    var id: String { rawValue }

    var title: String {
        switch self {
        case .editLastQueued: "Edit the last queued message"
        case .moveQueued: "Move the focused message"
        case .deleteQueued: "Delete the focused message"
        case .stopFromComposer: "Stop the agent"
        }
    }

    /// One keycap each.
    var keys: [String] {
        switch self {
        case .editLastQueued: ["↑"]
        case .moveQueued: ["⌥", "↑ ↓"]
        case .deleteQueued: ["⌫"]
        case .stopFromComposer: ["Esc"]
        }
    }

    /// As a tooltip spells it ("⌫", "⌥↑ ⌥↓").
    var display: String {
        switch self {
        case .moveQueued: "⌥↑ ⌥↓"
        default: keys.joined()
        }
    }
}

/// One key plus modifiers, in every representation the app needs: SwiftUI
/// `KeyboardShortcut` (menus), display string (hints and keycaps), and
/// ghostty keybind syntax (per-surface unbinds so the terminal lets the
/// chord through). `key` is a canonical token: a single lowercase character,
/// `left`/`right`/`up`/`down`, `return`, or `tab`.
struct KeyChord: Codable, Hashable {
    var key: String
    var command = false
    var shift = false
    var option = false
    var control = false

    init(key: String, command: Bool = false, shift: Bool = false, option: Bool = false, control: Bool = false) {
        self.key = key
        self.command = command
        self.shift = shift
        self.option = option
        self.control = control
    }

    /// A registry chord (`ActionRegistry`), field for field.
    init(_ spec: ChordSpec) {
        self.init(key: spec.key, command: spec.command, shift: spec.shift, option: spec.option, control: spec.control)
    }

    /// Both ⌘ keys pressed together: a gesture, not a key, so it has no menu key equivalent and
    /// nothing in a window answers it (`CaptureHotkey` reads the modifier bits). Stored as this
    /// reserved key name, so it persists and round-trips like any chord.
    static let bothCommandKey = "bothCommand"
    static let bothCommand = KeyChord(key: bothCommandKey, command: true)
    var isBothCommand: Bool { key == Self.bothCommandKey }

    /// A right-hand modifier held alone (Dictation's hold to talk), stored as its name with its modifier set.
    init(holdKey: DictationHoldKey) {
        self.init(key: holdKey.rawValue, command: holdKey == .rightCommand, shift: holdKey == .rightShift,
                  option: holdKey == .rightOption, control: holdKey == .rightControl)
    }
    var holdKey: DictationHoldKey? { DictationHoldKey(rawValue: key) }

    // MARK: Display (⌃⌥⇧⌘ in Apple's canonical order)

    var display: String {
        if isBothCommand { return "⌘ ⌘" }
        if let holdKey { return holdKey.display }
        var s = ""
        if control { s += "⌃" }
        if option { s += "⌥" }
        if shift { s += "⇧" }
        if command { s += "⌘" }
        return s + Self.displayKey(key)
    }

    static func displayKey(_ key: String) -> String {
        switch key {
        case "left": return "←"
        case "right": return "→"
        case "up": return "↑"
        case "down": return "↓"
        case "return": return "↩"
        case "tab": return "⇥"
        default: return key.uppercased()
        }
    }

    // MARK: SwiftUI

    var keyEquivalent: KeyEquivalent {
        switch key {
        case "left": return .leftArrow
        case "right": return .rightArrow
        case "up": return .upArrow
        case "down": return .downArrow
        case "return": return .return
        case "tab": return .tab
        default: return KeyEquivalent(key.first ?? " ")
        }
    }

    var eventModifiers: EventModifiers {
        var m: EventModifiers = []
        if command { m.insert(.command) }
        if shift { m.insert(.shift) }
        if option { m.insert(.option) }
        if control { m.insert(.control) }
        return m
    }

    var shortcut: KeyboardShortcut {
        KeyboardShortcut(keyEquivalent, modifiers: eventModifiers)
    }

    /// Whether a key press in a view is this chord: its key with exactly its four modifiers.
    func matches(_ press: KeyPress) -> Bool { matches(key: press.key, modifiers: press.modifiers) }

    func matches(key: KeyEquivalent, modifiers: EventModifiers) -> Bool {
        key == keyEquivalent && modifiers.intersection([.command, .shift, .option, .control]) == eventModifiers
    }

    /// Whether a key event is this chord (the composer's key monitor).
    func matches(_ event: NSEvent) -> Bool {
        event.type == .keyDown && KeyChord(event: event) == self
    }

    // MARK: Ghostty

    var ghosttyChord: String {
        var parts: [String] = []
        if control { parts.append("ctrl") }
        if option { parts.append("alt") }
        if shift { parts.append("shift") }
        if command { parts.append("cmd") }
        parts.append(Self.ghosttyKey(key))
        return parts.joined(separator: "+")
    }

    static func ghosttyKey(_ key: String) -> String {
        switch key {
        case "[": return "left_bracket"
        case "]": return "right_bracket"
        case ",": return "comma"
        case ".": return "period"
        case "/": return "slash"
        case ";": return "semicolon"
        case "'": return "apostrophe"
        case "\\": return "backslash"
        case "-": return "minus"
        case "=": return "equal"
        case "`": return "grave_accent"
        case "return": return "enter"
        default: return key // letters and left/right/up/down pass through
        }
    }

    // MARK: Capture

    /// Chord from a recorder key event; nil for keys the app does not accept
    /// (space, function keys…).
    init?(event: NSEvent) {
        guard let token = Self.token(keyCode: event.keyCode, characters: event.charactersIgnoringModifiers) else {
            return nil
        }
        let flags = event.modifierFlags
        self.init(
            key: token,
            command: flags.contains(.command),
            shift: flags.contains(.shift),
            option: flags.contains(.option),
            control: flags.contains(.control)
        )
    }

    /// The four app-relevant modifiers as NSEvent flags. Shared by badge
    /// reveal and the navigation keyDown fast path so the two can never
    /// disagree about what a chord's modifiers mean.
    var modifierFlags: NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if command { flags.insert(.command) }
        if shift { flags.insert(.shift) }
        if option { flags.insert(.option) }
        if control { flags.insert(.control) }
        return flags
    }

    /// Digit-row value for a key code, layout-independent — the digit
    /// families (⌘1–9, shell digits) must match by physical key
    /// because `charactersIgnoringModifiers` does not ignore shift (⇧1
    /// reads "!"), mirroring ghostty's `physical:` unbind spellings.
    static func digit(keyCode: UInt16) -> Int? {
        switch keyCode {
        case 18: return 1
        case 19: return 2
        case 20: return 3
        case 21: return 4
        case 23: return 5
        case 22: return 6
        case 26: return 7
        case 28: return 8
        case 25: return 9
        default: return nil
        }
    }

    /// Pure token mapping, separated from NSEvent for testability.
    static func token(keyCode: UInt16, characters: String?) -> String? {
        switch keyCode {
        case 123: return "left"
        case 124: return "right"
        case 125: return "down"
        case 126: return "up"
        case 36, 76: return "return"
        case 48: return "tab"
        default: break
        }
        guard let ch = characters?.lowercased().first,
              "abcdefghijklmnopqrstuvwxyz0123456789[],./;'\\-=`".contains(ch) else {
            return nil
        }
        return String(ch)
    }
}

/// User keybindings: defaults from `ShortcutAction`, overrides persisted in
/// UserDefaults. Menus, hints, and per-surface ghostty unbinds all read from
/// here, so a custom chord is wired everywhere or nowhere.
@MainActor
@Observable
final class KeybindingsStore {
    static let shared = KeybindingsStore()
    static let defaultsKey = "shepherd.keybindings"

    private(set) var overrides: [ShortcutAction: KeyChord]

    /// True while the Settings shortcut recorder is capturing. The view
    /// model's navigation keyDown fast path checks this and stands down so
    /// the recorder can capture chords that would otherwise be consumed.
    @ObservationIgnored var isRecording = false

    private let store: UserDefaults

    init(store: UserDefaults = .standard) {
        self.store = store
        if let data = store.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode([String: KeyChord].self, from: data) {
            overrides = Dictionary(uniqueKeysWithValues: decoded.compactMap { key, chord in
                ShortcutAction(rawValue: key).map { ($0, chord) }
            })
        } else {
            overrides = [:]
        }
    }

    func chord(for action: ShortcutAction) -> KeyChord {
        overrides[action] ?? action.defaultChord
    }

    func display(_ action: ShortcutAction) -> String {
        chord(for: action).display
    }

    func shortcut(_ action: ShortcutAction) -> KeyboardShortcut { chord(for: action).shortcut }
    func isDefault(_ action: ShortcutAction) -> Bool { overrides[action] == nil }

    func display(_ fixed: FixedChord) -> String { fixed.display }

    /// The composer's ↩ (fixed): it sends, or queues or steers per Settings while pi works.
    var sendDisplay: String { KeyChord(key: "return").display }

    /// The question dock's keys (fixed; QuestionStates › Keyboard) as its tooltips spell them:
    /// ↩ answers, Esc hides or shows it, and 1–9 pick its options.
    var questionKeys: SHQuestionDockKeys { SHQuestionDockKeys(answer: sendDisplay, hide: "Esc") }

    // MARK: Assignment

    enum AssignmentError: Error, Equatable, CustomStringConvertible {
        /// Without ⌘ a chord would be a plain terminal keystroke; every
        /// unbound chord must stay out of the typing alphabet, except the composer's Shift-Tab.
        case missingCommand
        /// ⌘1–9 (agent selection), ⌘, (Settings), and the plain-⌘ system and
        /// terminal chords (quit/hide, copy/paste/undo/select-all).
        case reservedChord
        case conflict(ShortcutAction)

        var description: String {
            switch self {
            case .missingCommand: return "shortcuts must include ⌘ — plain keys belong to the terminal"
            case .reservedChord: return "that chord is reserved (⌘1–9, ⌘, and system/terminal chords like ⌘Q ⌘C ⌘V)"
            case .conflict(let other): return "already used by “\(other.title)”"
            }
        }
    }

    /// Plain-⌘ chords that must never be taken from the system or ghostty.
    private static let reservedPlainCommandKeys: Set<String> = [
        "q", "h", "m", ",", "c", "v", "x", "a", "z",
    ]

    func validate(_ chord: KeyChord, for action: ShortcutAction) -> AssignmentError? {
        // Both ⌘ keys is Screen capture's alone; its other chords need a key Carbon can register.
        if chord.isBothCommand, action != .screenCapture { return .reservedChord }
        if action == .screenCapture, !chord.isBothCommand, CarbonKeyCode.code(for: chord.key) == nil { return .reservedChord }
        // Hold to talk is one key held alone, and only it is.
        if (chord.holdKey != nil) != (action == .dictate) { return .reservedChord }
        if chord.holdKey != nil {
            for other in ShortcutAction.allCases where other != action && self.chord(for: other) == chord { return .conflict(other) }
            return nil
        }
        guard chord.command || (action == .cycleThinkingLevel && chord == action.defaultChord) else { return .missingCommand }
        if let first = chord.key.first, first.isNumber { return .reservedChord }
        if chord.key == "tab", chord.command, !chord.option && !chord.control { return .reservedChord }
        if !chord.shift && !chord.option && !chord.control,
           Self.reservedPlainCommandKeys.contains(chord.key) {
            return .reservedChord
        }
        for other in ShortcutAction.allCases where other != action && other.sharesScope(with: action) {
            if self.chord(for: other) == chord { return .conflict(other) }
        }
        return nil
    }

    /// Applies `chord` to `action`; returns the rejection reason, or nil on
    /// success. Assigning an action its own default clears the override.
    @discardableResult
    func assign(_ chord: KeyChord, to action: ShortcutAction) -> AssignmentError? {
        if let error = validate(chord, for: action) { return error }
        if chord == action.defaultChord {
            overrides.removeValue(forKey: action)
        } else {
            overrides[action] = chord
        }
        persist()
        return nil
    }

    @discardableResult
    func reset(_ action: ShortcutAction) -> AssignmentError? {
        assign(action.defaultChord, to: action)
    }

    func resetAll() {
        overrides = [:]
        store.removeObject(forKey: Self.defaultsKey)
    }

    private func persist() {
        let raw = Dictionary(uniqueKeysWithValues: overrides.map { ($0.key.rawValue, $0.value) })
        if raw.isEmpty {
            store.removeObject(forKey: Self.defaultsKey)
        } else if let data = try? JSONEncoder().encode(raw) {
            store.set(data, forKey: Self.defaultsKey)
        }
    }

    /// Ghostty `keybind = <chord>=unbind` entries for every custom chord, so
    /// a focused terminal lets the rebound shortcut reach the app. Default
    /// chords are already in TerminalSurfaceKit's own unbind list.
    var customGhosttyUnbinds: [String] {
        overrides.filter { $0.key.reachesPastTerminals }.values.map(\.ghosttyChord).sorted()
    }
}
