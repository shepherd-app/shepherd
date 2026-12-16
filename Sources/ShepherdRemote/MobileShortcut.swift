import SwiftUI

/// The iOS client's shortcuts. macOS keeps its rebindable defaults in KeybindingsStore.
public enum MobileShortcut: CaseIterable, Sendable {
    case search, goTo, newThread, newWindow, stop, rename, previousThread, nextThread, previousNeedingYou, nextNeedingYou, focusComposer
    case toggleSidebar, toggleSidePane, chooseModel, chooseSpace, toggleTerminal
    case saveFile, alternateSend, find, findInBrowser, stopAll

    /// The registry command this shortcut presses (`ActionRegistry`); the Mac's store keeps the
    /// same ids, so one definition serves both platforms.
    public var actionID: String {
        switch self {
        case .search: "commandPalette"
        case .goTo: "quickOpen"
        case .newThread: "newAgent"
        case .newWindow: "newWindow"
        case .stop: "stopAgent"
        case .rename: "renameAgent"
        case .previousThread: "previousAgent"
        case .nextThread: "nextAgent"
        case .previousNeedingYou: "previousNeedingYou"
        case .nextNeedingYou: "nextNeedingYou"
        case .focusComposer: "focusComposer"
        case .toggleSidebar: "toggleSidebar"
        case .toggleSidePane: "toggleRightPane"
        case .chooseModel: "modelPicker"
        case .chooseSpace: "chooseSpace"
        case .toggleTerminal: "toggleTerminal"
        case .saveFile: "saveProjectFile"
        case .alternateSend: "alternateSend"
        case .find: "findInThread"
        case .findInBrowser: "findInBrowser"
        case .stopAll: "stopAllWorking"
        }
    }

    public var definition: ActionDefinition? { ActionRegistry.definition(id: actionID) }

    /// The registry's iOS chord for this command. iPadOS uses ⌘. to cancel and ⌘↑/↓ to move the
    /// insertion point, so Stop is ⇧⌘X and the thread walks take ⌃; the palette in its Go to
    /// scope is ⌘P, as the app prints nothing for Print to take it.
    public var shortcut: KeyboardShortcut {
        guard let spec = definition?.ios else {
            fatalError("MobileShortcut \(actionID) has no registry chord")
        }
        return spec.shortcut
    }

    /// A letter shortcut as the Mac shows it ("⌘N", "⇧⌘S"): the sidebar's New thread row names its chord this way.
    public var display: String {
        let chord = shortcut
        let modifiers = [(EventModifiers.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
            .filter { chord.modifiers.contains($0.0) }.map(\.1).joined()
        return modifiers + String(chord.key.character).uppercased()
    }
}
