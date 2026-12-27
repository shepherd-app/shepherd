import Foundation

/// Single-key list navigation (Lists in the registry): while a list has keyboard focus and no
/// text field, terminal or Browser page does, plain keys move, open and act on rows. The Mac
/// answers them from its key-down monitor (`ShepherdViewModel+ListNavigation`); the classifier
/// itself is platform-neutral and pure, so the gating — the part that could swallow a keystroke
/// meant for typing — is directly testable on either platform.
public enum ListNavigation {
    public enum Action: Equatable, Sendable {
        case moveNext, movePrevious, open, focusFilter, archive, archiveConfirm, rename, pin, contextMenu, returnToList
    }

    /// Where the keyboard is, as the gate reads it. `listEngaged` is the surface's list-focus
    /// flag; the rest is the first responder and what is presented over the window.
    public struct Focus: Sendable {
        public var textFocused = false
        public var terminalFocused = false
        public var browserFocused = false
        public var modalPresented = false
        public var listEngaged = false
        public var threadVisible = false
        public var listAvailable = false
        public var paneDetailOpen = false

        public init(textFocused: Bool = false, terminalFocused: Bool = false, browserFocused: Bool = false,
                    modalPresented: Bool = false, listEngaged: Bool = false, threadVisible: Bool = false,
                    listAvailable: Bool = false, paneDetailOpen: Bool = false) {
            self.textFocused = textFocused
            self.terminalFocused = terminalFocused
            self.browserFocused = browserFocused
            self.modalPresented = modalPresented
            self.listEngaged = listEngaged
            self.threadVisible = threadVisible
            self.listAvailable = listAvailable
            self.paneDetailOpen = paneDetailOpen
        }
    }

    /// Key event → list action, or nil to let the event fall through. Plain keys only: any
    /// ⌘/⌥/⌃ chord is the app's or the text field's; ⇧ is allowed on letters (caps), never on
    /// arrows, Return or ⌫.
    public static func action(
        keyCode: UInt16, characters: String?,
        command: Bool, shift: Bool, option: Bool, control: Bool,
        focus: Focus
    ) -> Action? {
        guard !focus.textFocused, !focus.terminalFocused, !focus.browserFocused, !focus.modalPresented else { return nil }
        if keyCode == 53 { // ⎋: into the list from the thread, back out again from the list.
            guard !command, !shift, !option, !control else { return nil }
            if focus.listEngaged { return .returnToList }
            guard focus.listAvailable, focus.threadVisible || focus.paneDetailOpen else { return nil }
            return .returnToList
        }
        guard focus.listEngaged, !command, !option, !control else { return nil }
        if keyCode == 51 { return shift ? nil : .archiveConfirm } // ⌫
        guard let token = token(keyCode: keyCode, characters: characters) else { return nil }
        switch token {
        case "down": return shift ? nil : .moveNext
        case "up": return shift ? nil : .movePrevious
        case "j": return .moveNext
        case "k": return .movePrevious
        case "return": return shift ? nil : .open
        case "/": return .focusFilter
        case "x": return .archive
        case "r": return .rename
        case "p": return .pin
        case ".": return .contextMenu
        default: return nil
        }
    }

    /// Cursor motion: clamped at both ends (a list is not a ring), entering at the near end
    /// when nothing is current yet.
    public static func movedIndex(count: Int, current: Int?, delta: Int) -> Int? {
        guard count > 0 else { return nil }
        let start = current ?? (delta > 0 ? -1 : count)
        return min(max(start + delta, 0), count - 1)
    }

    /// Physical key → canonical token, as the Mac recorder spells it (arrows, Return, Tab by
    /// key code; letters and punctuation by character, lowercased).
    public static func token(keyCode: UInt16, characters: String?) -> String? {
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
