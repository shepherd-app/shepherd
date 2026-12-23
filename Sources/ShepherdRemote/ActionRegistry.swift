import SwiftUI

/// One chord, platform-neutral: a canonical key token (`n`, `up`, `return`, `tab`, `/`, `.`, `[`)
/// plus its four modifiers, spelled the same way the Mac's keybinding store spells it. The special
/// Mac gestures ride along as key tokens (`bothCommand`, and a dictation hold key's raw value), so
/// the defaults cross-check against the store's own chords.
public struct ChordSpec: Equatable, Hashable, Sendable {
    public var key: String
    public var command = false
    public var shift = false
    public var option = false
    public var control = false

    public init(key: String, command: Bool = false, shift: Bool = false, option: Bool = false, control: Bool = false) {
        self.key = key
        self.command = command
        self.shift = shift
        self.option = option
        self.control = control
    }

    /// Both ⌘ keys pressed together (Screen capture's alone).
    public static let bothCommandKey = "bothCommand"
    public var isBothCommand: Bool { key == Self.bothCommandKey }

    /// A right-hand modifier held alone (Dictation's hold to talk), by its `DictationHoldKey` raw value.
    public var holdKeyRawValue: String? {
        switch key {
        case "rightCommand", "rightOption", "rightControl", "rightShift": key
        default: nil
        }
    }

    // MARK: Display (⌃⌥⇧⌘ in Apple's canonical order)

    public var display: String {
        if isBothCommand { return "⌘ ⌘" }
        if let holdKeyRawValue {
            switch holdKeyRawValue {
            case "rightCommand": return "right ⌘"
            case "rightOption": return "right ⌥"
            case "rightControl": return "right ⌃"
            default: return "right ⇧"
            }
        }
        var s = ""
        if control { s += "⌃" }
        if option { s += "⌥" }
        if shift { s += "⇧" }
        if command { s += "⌘" }
        return s + Self.displayKey(key)
    }

    public static func displayKey(_ key: String) -> String {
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

    public var keyEquivalent: KeyEquivalent {
        switch key {
        case "left": return .leftArrow
        case "right": return .rightArrow
        case "up": return .upArrow
        case "down": return .downArrow
        case "return": return .return
        case "tab": return .tab
        case "delete": return .delete
        case "escape": return .escape
        default: return KeyEquivalent(key.first ?? " ")
        }
    }

    public var eventModifiers: EventModifiers {
        var m: EventModifiers = []
        if command { m.insert(.command) }
        if shift { m.insert(.shift) }
        if option { m.insert(.option) }
        if control { m.insert(.control) }
        return m
    }

    public var shortcut: KeyboardShortcut {
        KeyboardShortcut(keyEquivalent, modifiers: eventModifiers)
    }
}

/// Where a chord is answered, and whether two actions can be pressed in the same place (so they
/// cannot share a chord). Mirrors the Mac store's scopes: app-wide meets every other; the canvas
/// meets no other scope; the Browser sits beside a composer's thread; Find in Thread and the
/// global capture gesture meet everything.
public enum ActionScope: Hashable, Sendable {
    case app, composer, canvas, browser, global, thread

    public func sharesScope(with other: ActionScope) -> Bool {
        if self == .global || other == .global || self == .thread || other == .thread { return true }
        if self == .app || other == .app || self == other { return true }
        return Set([self, other]) == [.composer, .browser]
    }
}

/// The platforms a command exists on. A hardware-keyboard command on iPhone and iPad is `.iOS`;
/// the Mac's rebindable set is `.macOS`.
public struct ActionPlatforms: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let macOS = ActionPlatforms(rawValue: 1 << 0)
    public static let iOS = ActionPlatforms(rawValue: 1 << 1)
}

/// When a command is available, as the help sheet and menus should say it. The menu's own
/// enablement stays with each menu; this is the one place the rule is named.
public enum ActionAvailability: Sendable {
    case always
    /// A thread is on screen.
    case visibleThread
    /// A thread is selected (the Agent menu's target).
    case selection
    /// The composer has focus, or a queued message in it does.
    case composer
    /// A design's canvas is on screen.
    case canvas
    /// A thread's Browser tab shows.
    case browser
    /// The New thread page is on screen.
    case newThreadPage
    /// A thread is on screen, or the New thread page is.
    case visibleThreadOrNewThread
    /// A terminal panel is showing.
    case terminalPanel
    /// A list (sidebar, Project tasks) has keyboard focus and no text field, terminal or Browser does.
    case inList
    /// While an experiment is on; the text names it.
    case experiment(String)

    /// One line for the help sheet; nil when availability needs no saying.
    public var text: String? {
        switch self {
        case .always: nil
        case .visibleThread: "When a thread is on screen"
        case .selection: "When a thread is selected"
        case .composer: "In the composer"
        case .canvas: "Over a design"
        case .browser: "In a thread's Browser"
        case .newThreadPage: "On the New thread page"
        case .visibleThreadOrNewThread: "In a thread or on the New thread page"
        case .terminalPanel: "While the terminal panel shows"
        case .inList: "In a list, no text field focused"
        case .experiment(let name): name
        }
    }
}

/// The help sheet's and Settings ▸ Keyboard's sections, in display order.
public enum ActionGroup: CaseIterable, Sendable {
    case agents, navigation, thread, window, terminal, browser, designs, files, capture, dictation, lists

    public var title: String {
        switch self {
        case .agents: "Agents"
        case .navigation: "Navigation"
        case .thread: "Thread"
        case .window: "Window"
        case .terminal: "Terminal"
        case .browser: "Browser"
        case .designs: "Designs"
        case .files: "Files"
        case .capture: "Screen capture"
        case .dictation: "Dictation"
        case .lists: "Lists"
        }
    }
}

/// One command, defined once: its id, title, group, platforms, availability rule and each
/// platform's default chord. The Mac menu bar, the ⌘K and ⌘P palettes, Settings ▸ Keyboard and
/// the Keyboard Shortcuts help sheet all read titles and chords from here (the Mac's current,
/// possibly rebound, chord comes from its store), so a command cannot drift between surfaces.
/// `id` is the Mac store's persisted name for every rebindable Mac action, and the mobile
/// shortcut's action id on iOS.
public struct ActionDefinition: Identifiable, Sendable {
    public var id: String
    public var title: String
    public var group: ActionGroup
    public var platforms: ActionPlatforms
    public var availability: ActionAvailability
    public var scope: ActionScope
    /// The Mac's default chord; nil on iOS-only commands and fixed families (digits, tabs).
    public var mac: ChordSpec?
    /// The iPad and iPhone hardware-keyboard chord; nil where the platform has none.
    public var ios: ChordSpec?
    /// A fixed chord with no single combination to spell (⌘1–9, ⌃1–7), as the help sheet shows it.
    public var fixedDisplay: String?
    /// Whether Settings ▸ Keyboard lists it for rebinding. Save (⌘S) and the alternate send keep
    /// their own rows, so they stay out of the generated groups.
    public var inSettings = true

    public init(id: String, title: String, group: ActionGroup, platforms: ActionPlatforms,
                availability: ActionAvailability = .always, scope: ActionScope = .app,
                mac: ChordSpec? = nil, ios: ChordSpec? = nil, fixedDisplay: String? = nil,
                inSettings: Bool = true) {
        self.id = id
        self.title = title
        self.group = group
        self.platforms = platforms
        self.availability = availability
        self.scope = scope
        self.mac = mac
        self.ios = ios
        self.fixedDisplay = fixedDisplay
        self.inSettings = inSettings
    }

    /// The title in sentence case, for Settings rows ("Show or hide sidebar").
    public var sentenceTitle: String { title.prefix(1) + title.dropFirst().lowercased() }

    func chord(for platform: ActionPlatforms) -> ChordSpec? {
        if platform.contains(.macOS) { return mac }
        if platform.contains(.iOS) { return ios }
        return nil
    }

    public func display(for platform: ActionPlatforms) -> String? {
        // A fixed spelling ("j ↓", "⌫") wins over the single chord it stands with, so the help
        // sheet reads as the boards spell plain keys.
        fixedDisplay ?? chord(for: platform)?.display
    }
}

/// Every command, listed once. Order within a group is Settings ▸ Keyboard's order on the Mac.
public enum ActionRegistry {
    private static func c(_ key: String, _ mods: EventModifiers = [.command]) -> ChordSpec {
        ChordSpec(key: key, command: mods.contains(.command), shift: mods.contains(.shift),
                  option: mods.contains(.option), control: mods.contains(.control))
    }

    public static let all: [ActionDefinition] = [
        // Agents (Settings ▸ Keyboard's first group, in its order).
        .init(id: "newAgent", title: "New Thread", group: .agents, platforms: [.macOS, .iOS],
              mac: c("n"), ios: c("n")),
        .init(id: "newWindow", title: "New Window", group: .agents, platforms: [.iOS],
              ios: c("n", [.command, .option])),
        .init(id: "chooseSpace", title: "Choose Space…", group: .agents, platforms: [.macOS, .iOS],
              availability: .newThreadPage, mac: c("p", [.command, .option]), ios: c("p", [.command, .option])),
        .init(id: "newSpace", title: "New Space…", group: .agents, platforms: [.macOS],
              mac: c("n", [.command, .shift])),
        .init(id: "newProject", title: "New Project…", group: .agents, platforms: [.macOS],
              availability: .experiment("While Projects is on"), mac: c("n", [.command, .option])),
        .init(id: "renameAgent", title: "Rename Agent…", group: .agents, platforms: [.macOS, .iOS],
              availability: .selection, mac: c("r"), ios: c("r")),
        .init(id: "nextAgent", title: "Next Agent", group: .agents, platforms: [.macOS, .iOS],
              mac: c("down"), ios: c("down", [.command, .control])),
        .init(id: "previousAgent", title: "Previous Agent", group: .agents, platforms: [.macOS, .iOS],
              mac: c("up"), ios: c("up", [.command, .control])),
        .init(id: "nextNeedingYou", title: "Next Needing You", group: .agents, platforms: [.macOS, .iOS],
              availability: .experiment("When a thread is waiting on you"), mac: c("down", [.command, .shift]),
              ios: c("down", [.command, .control, .shift])),
        .init(id: "previousNeedingYou", title: "Previous Needing You", group: .agents, platforms: [.macOS, .iOS],
              availability: .experiment("When a thread is waiting on you"), mac: c("up", [.command, .shift]),
              ios: c("up", [.command, .control, .shift])),
        .init(id: "reviewNext", title: "Review Next", group: .agents, platforms: [.macOS],
              availability: .experiment("While the review queue is not empty"), mac: c("r", [.command, .shift, .option])),
        .init(id: "deleteAgent", title: "Delete Agent", group: .agents, platforms: [.macOS],
              availability: .selection, mac: c("w", [.command, .shift])),
        .init(id: "commandPalette", title: "Command Palette", group: .agents, platforms: [.macOS, .iOS],
              mac: c("k"), ios: c("k")),
        .init(id: "quitAndStopAgents", title: "Quit and Stop Agents", group: .agents, platforms: [.macOS],
              availability: .experiment("While the background service runs the agents"), mac: c("q", [.command, .option])),
        .init(id: "agentDigits", title: "Jump to a Recent Thread", group: .agents, platforms: [.macOS],
              fixedDisplay: "⌘1–9", inSettings: false),
        // Navigation.
        .init(id: "quickOpen", title: "Go to…", group: .navigation, platforms: [.macOS, .iOS],
              mac: c("p"), ios: c("p")),
        .init(id: "focusComposer", title: "Focus Composer", group: .navigation, platforms: [.macOS, .iOS],
              availability: .visibleThread, mac: c("/"), ios: c("/")),
        .init(id: "findInThread", title: "Find in Thread", group: .navigation, platforms: [.macOS, .iOS],
              availability: .visibleThread, scope: .thread, mac: c("f"), ios: c("f")),
        .init(id: "keyboardShortcuts", title: "Keyboard Shortcuts", group: .navigation, platforms: [.macOS, .iOS],
              mac: c("/", [.command, .shift]), ios: c("/", [.command, .shift]), inSettings: false),
        // Thread.
        .init(id: "stopAgent", title: "Stop Agent", group: .thread, platforms: [.macOS, .iOS],
              availability: .visibleThread, mac: c("."), ios: c("x", [.command, .shift])),
        .init(id: "stopAllWorking", title: "Stop All Working Threads", group: .thread, platforms: [.macOS, .iOS],
              availability: .experiment("While a thread is working"), mac: c(".", [.command, .option]),
              ios: c(".", [.command, .option])),
        .init(id: "modelPicker", title: "Choose Model…", group: .thread, platforms: [.macOS, .iOS],
              availability: .visibleThreadOrNewThread, mac: c("m", [.command, .shift]), ios: c("m", [.command, .shift])),
        .init(id: "alternateSend", title: "Send and Steer Now", group: .thread, platforms: [.macOS, .iOS],
              availability: .composer, scope: .composer, mac: c("return"), ios: c("return"), inSettings: false),
        .init(id: "cycleThinkingLevel", title: "Cycle Thinking Level", group: .thread, platforms: [.macOS],
              availability: .composer, scope: .composer,
              mac: ChordSpec(key: "tab", shift: true)),
        .init(id: "previousTurn", title: "Previous Turn", group: .thread, platforms: [.macOS],
              availability: .visibleThread, mac: c("up", [.command, .option])),
        .init(id: "nextTurn", title: "Next Turn", group: .thread, platforms: [.macOS],
              availability: .visibleThread, mac: c("down", [.command, .option])),
        .init(id: "inspectSubagent", title: "Inspect Subagent", group: .thread, platforms: [.macOS],
              availability: .visibleThread, mac: c("i")),
        // Window.
        .init(id: "toggleSidebar", title: "Show or Hide Sidebar", group: .window, platforms: [.macOS, .iOS],
              mac: c("s", [.command, .shift]), ios: c("s", [.command, .shift])),
        .init(id: "toggleRightPane", title: "Show or Hide Side Pane", group: .window, platforms: [.macOS, .iOS],
              availability: .visibleThread, mac: c("b", [.command, .shift]), ios: c("b", [.command, .shift])),
        // UsageA2: the Usage page in the main column.
        .init(id: "openUsage", title: "Open Usage", group: .window, platforms: [.macOS], mac: c("u")),
        .init(id: "settingsCommand", title: "Settings", group: .window, platforms: [.macOS],
              fixedDisplay: "⌘,", inSettings: false),
        .init(id: "sidePaneTabs", title: "Side Pane Tabs", group: .window, platforms: [.macOS],
              availability: .visibleThread, fixedDisplay: "⌃1–7", inSettings: false),
        // Terminal.
        // The terminal chords keep the names a saved chord was stored under (New Terminal was
        // Split Vertically, and so on), so their ids are those stored names.
        .init(id: "splitVertical", title: "New Terminal", group: .terminal, platforms: [.macOS],
              mac: c("d")),
        .init(id: "closePane", title: "Close Terminal", group: .terminal, platforms: [.macOS],
              availability: .terminalPanel, mac: c("w")),
        .init(id: "focusNextPane", title: "Next Terminal", group: .terminal, platforms: [.macOS],
              mac: c("]", [.command, .shift])),
        .init(id: "focusPreviousPane", title: "Previous Terminal", group: .terminal, platforms: [.macOS],
              mac: c("[", [.command, .shift])),
        .init(id: "toggleTerminal", title: "Show or Hide Terminal", group: .terminal, platforms: [.macOS, .iOS],
              mac: c("j"), ios: c("j")),
        .init(id: "maximizeTerminal", title: "Maximize or Restore Terminal", group: .terminal, platforms: [.macOS],
              mac: c("return", [.command, .shift])),
        // Browser. Find in Page shares ⌘F with Find in Thread: focus routes it (a focused page
        // takes this, everywhere else the thread's), so the pair never answers the same press
        // (`clashes` below). Find Next/Previous are fixed ⌘G/⇧⌘G, as in Safari's menus.
        .init(id: "findInBrowser", title: "Find in Page", group: .browser, platforms: [.macOS, .iOS],
              availability: .browser, scope: .browser, mac: c("f"), ios: c("f")),
        .init(id: "findNextInBrowser", title: "Find Next", group: .browser, platforms: [.macOS, .iOS],
              availability: .browser, scope: .browser, mac: c("g"), ios: c("g"), inSettings: false),
        .init(id: "findPreviousInBrowser", title: "Find Previous", group: .browser, platforms: [.macOS, .iOS],
              availability: .browser, scope: .browser, mac: c("g", [.command, .shift]), ios: c("g", [.command, .shift]),
              inSettings: false),
        .init(id: "focusAddressBar", title: "Focus Address Bar", group: .browser, platforms: [.macOS],
              availability: .browser, scope: .browser, mac: c("l")),
        .init(id: "selectElement", title: "Select an Element", group: .browser, platforms: [.macOS],
              availability: .browser, scope: .browser, mac: c("c", [.command, .shift])),
        .init(id: "browserNewTab", title: "New Browser Tab", group: .browser, platforms: [.macOS],
              availability: .browser, scope: .browser, mac: c("t")),
        // Reload and Close Tab share ⌘R and ⌘W with Rename and Close Terminal by routing (`routedPairs`):
        // reload answers with the pointer over the pane or the keyboard in the page, close only the latter.
        .init(id: "browserReload", title: "Reload Page", group: .browser, platforms: [.macOS],
              availability: .browser, scope: .browser, mac: c("r")),
        .init(id: "browserCloseTab", title: "Close Browser Tab", group: .browser, platforms: [.macOS],
              availability: .browser, scope: .browser, mac: c("w")),
        // Designs.
        .init(id: "importDesign", title: "Import Claude Design Project…", group: .designs, platforms: [.macOS],
              availability: .experiment("While the Design tool is on"), mac: c("i", [.command, .shift])),
        .init(id: "designJump", title: "Jump to a Board…", group: .designs, platforms: [.macOS],
              availability: .canvas, mac: c("p", [.command, .shift])),
        .init(id: "implementInThread", title: "Implement in a Thread…", group: .designs, platforms: [.macOS],
              availability: .canvas, scope: .canvas, mac: c("return")),
        .init(id: "copyDesignReference", title: "Copy Design Reference", group: .designs, platforms: [.macOS],
              availability: .canvas, scope: .canvas, mac: c("c", [.command, .shift])),
        .init(id: "designJumpBack", title: "Back After a Jump", group: .designs, platforms: [.macOS],
              availability: .canvas, scope: .canvas, mac: c("[", [.command])),
        // Files (Save keeps its standard chord and its own surfaces, so Settings does not list it).
        .init(id: "saveProjectFile", title: "Save Space File", group: .files, platforms: [.macOS, .iOS],
              availability: .experiment("When a space file is open"), mac: c("s"), ios: c("s"),
              inSettings: false),
        // Screen capture and dictation (each behind its experiment).
        .init(id: "screenCapture", title: "Start or Finish Screen Capture", group: .capture, platforms: [.macOS],
              availability: .experiment("While Screen capture is on"), scope: .global,
              mac: ChordSpec(key: ChordSpec.bothCommandKey, command: true)),
        .init(id: "dictate", title: "Hold to Talk", group: .dictation, platforms: [.macOS],
              availability: .composer, scope: .composer,
              mac: ChordSpec(key: "rightCommand", command: true)),
        // Lists: plain keys (no modifiers), answered only while a list has focus and no text
        // field, terminal or Browser does (`ListNavigation` on both platforms). Fixed everywhere.
        .init(id: "listNext", title: "Next in List", group: .lists, platforms: [.macOS, .iOS],
              availability: .inList, mac: c("j", []), ios: c("j", []), fixedDisplay: "j ↓"),
        .init(id: "listPrevious", title: "Previous in List", group: .lists, platforms: [.macOS, .iOS],
              availability: .inList, mac: c("k", []), ios: c("k", []), fixedDisplay: "k ↑"),
        .init(id: "listOpen", title: "Open in List", group: .lists, platforms: [.macOS, .iOS],
              availability: .inList, mac: c("return", []), ios: c("return", []), fixedDisplay: "↩"),
        .init(id: "listFilter", title: "Search from List", group: .lists, platforms: [.macOS, .iOS],
              availability: .inList, mac: c("/", []), ios: c("/", []), fixedDisplay: "/"),
        .init(id: "listArchive", title: "Archive Thread", group: .lists, platforms: [.macOS, .iOS],
              availability: .inList, mac: c("x", []), ios: c("x", []), fixedDisplay: "x"),
        .init(id: "listArchiveConfirm", title: "Archive Thread with Confirmation", group: .lists, platforms: [.macOS, .iOS],
              availability: .inList, mac: c("delete", []), ios: c("delete", []), fixedDisplay: "⌫"),
        .init(id: "listRename", title: "Rename in List", group: .lists, platforms: [.macOS, .iOS],
              availability: .inList, mac: c("r", []), ios: c("r", []), fixedDisplay: "r"),
        .init(id: "listPin", title: "Pin in List", group: .lists, platforms: [.macOS, .iOS],
              availability: .inList, mac: c("p", []), ios: c("p", []), fixedDisplay: "p"),
        .init(id: "listContextMenu", title: "Row Menu in List", group: .lists, platforms: [.macOS, .iOS],
              availability: .inList, mac: c(".", []), ios: c(".", []), fixedDisplay: "."),
        .init(id: "listReturn", title: "Return Focus to List", group: .lists, platforms: [.macOS, .iOS],
              availability: .inList, mac: c("escape", []), ios: c("escape", []), fixedDisplay: "Esc", inSettings: false),
    ]

    public static func definition(id: String) -> ActionDefinition? {
        all.first { $0.id == id }
    }

    public static func definitions(in group: ActionGroup) -> [ActionDefinition] {
        all.filter { $0.group == group }
    }

    public static func definitions(for platform: ActionPlatforms) -> [ActionDefinition] {
        all.filter { $0.platforms.contains(platform) }
    }

    /// One help row: a command as the sheet lists it, with this platform's chord (the caller's
    /// current, possibly rebound, Mac chord when it passes `display`).
    public struct HelpRow: Equatable, Sendable {
        public var id: String
        public var title: String
        public var display: String?
        public var availability: String?

        public init(id: String, title: String, display: String?, availability: String?) {
            self.id = id
            self.title = title
            self.display = display
            self.availability = availability
        }
    }

    /// The help sheet's rows for a platform, grouped in display order. `display` overrides a
    /// definition's default chord (a rebound Mac chord); fixed rows keep their fixed spelling.
    public static func helpGroups(platform: ActionPlatforms,
                                  display: ((ActionDefinition) -> String?)? = nil) -> [(group: ActionGroup, rows: [HelpRow])] {
        let display = display ?? { $0.display(for: platform) }
        return ActionGroup.allCases.compactMap { group in
            let rows = definitions(in: group)
                .filter { $0.platforms.contains(platform) }
                .map { HelpRow(id: $0.id, title: $0.title, display: display($0), availability: $0.availability.text) }
            return rows.isEmpty ? nil : (group, rows)
        }
    }

    /// The help sheet as plain text ("== Agents ==" sections, "Title — ⌘N" rows), for the
    /// snapshot test and any surface that lists shortcuts without views.
    public static func helpText(platform: ActionPlatforms,
                                display: ((ActionDefinition) -> String?)? = nil) -> String {
        helpGroups(platform: platform, display: display).flatMap { section in
            ["== \(section.group.title) =="] + section.rows.map { row in
                var line = row.title
                if let display = row.display { line += " — \(display)" }
                if let availability = row.availability { line += " (\(availability))" }
                return line
            }
        }.joined(separator: "\n")
    }

    /// Pairs that may share a chord because focus or the pointer routes each press to one of them.
    public static let routedPairs: [Set<String>] = [
        ["findInThread", "findInBrowser"], ["renameAgent", "browserReload"], ["closePane", "browserCloseTab"],
    ]

    /// Whether two definitions' chords clash on a platform: same chord, and scopes that can be
    /// pressed in the same place. iOS has one place (no scopes), so any equal chord clashes there.
    public static func clashes(_ a: ActionDefinition, _ b: ActionDefinition, on platform: ActionPlatforms) -> Bool {
        guard a.id != b.id, let chordA = a.chord(for: platform), let chordB = b.chord(for: platform),
              chordA == chordB else { return false }
        if routedPairs.contains([a.id, b.id]) { return false }
        if platform.contains(.iOS) { return true }
        return a.scope.sharesScope(with: b.scope)
    }
}
