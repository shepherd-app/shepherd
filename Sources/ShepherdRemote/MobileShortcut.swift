import SwiftUI

/// The iOS client's shortcuts. macOS keeps its rebindable defaults in KeybindingsStore.
public enum MobileShortcut: CaseIterable, Sendable {
    case search, goTo, newThread, newWindow, stop, rename, previousThread, nextThread, previousNeedingYou, nextNeedingYou, focusComposer
    case toggleSidebar, toggleSidePane, chooseModel, chooseSpace, toggleTerminal
    case saveFile, alternateSend, find

    public var shortcut: KeyboardShortcut {
        switch self {
        case .search: KeyboardShortcut("k")
        // The palette in its Go to scope, as the Mac's ⌘P. The app prints nothing, so no Print takes it.
        case .goTo: KeyboardShortcut("p")
        case .newThread: KeyboardShortcut("n")
        case .newWindow: KeyboardShortcut("n", modifiers: [.command, .option])
        // iPadOS uses ⌘. to cancel and ⌘↑/↓ to move the insertion point.
        case .stop: KeyboardShortcut("x", modifiers: [.command, .shift])
        case .rename: KeyboardShortcut("r")
        case .previousThread: KeyboardShortcut(.upArrow, modifiers: [.command, .control])
        case .nextThread: KeyboardShortcut(.downArrow, modifiers: [.command, .control])
        // The Mac's ⇧⌘↑/↓, with ⌃ as the thread walk has it: iPadOS's ⇧⌘↑/↓ select to the start or end of a field.
        case .previousNeedingYou: KeyboardShortcut(.upArrow, modifiers: [.command, .control, .shift])
        case .nextNeedingYou: KeyboardShortcut(.downArrow, modifiers: [.command, .control, .shift])
        case .focusComposer: KeyboardShortcut("/")
        case .toggleSidebar: KeyboardShortcut("s", modifiers: [.command, .shift])
        case .toggleSidePane: KeyboardShortcut("b", modifiers: [.command, .shift])
        case .chooseModel: KeyboardShortcut("m", modifiers: [.command, .shift])
        // New thread's repo, as the Mac's Choose Space… (⇧⌘P is the Mac's Jump to a Board…).
        case .chooseSpace: KeyboardShortcut("p", modifiers: [.command, .option])
        case .toggleTerminal: KeyboardShortcut("j")
        case .saveFile: KeyboardShortcut("s")
        case .alternateSend: KeyboardShortcut(.return)
        // The thread's find bar, over the system's Find (as the Mac's Edit ▸ Find…).
        case .find: KeyboardShortcut("f")
        }
    }

    /// A letter shortcut as the Mac shows it ("⌘N", "⇧⌘S"): the sidebar's New thread row names its chord this way.
    public var display: String {
        let chord = shortcut
        let modifiers = [(EventModifiers.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
            .filter { chord.modifiers.contains($0.0) }.map(\.1).joined()
        return modifiers + String(chord.key.character).uppercased()
    }
}
