import SwiftUI

/// The app-menu Settings item. Settings is an in-window surface, so the
/// command toggles view state rather than opening a second scene.
struct SettingsCommandButton: View {
    var vm: ShepherdViewModel?

    var body: some View {
        Button(vm?.showSettings == true ? "Back to App" : "Settings…") { vm?.showSettings.toggle() }
            .keyboardShortcut(",", modifiers: .command)
    }
}

// Never set `isMovableByWindowBackground` on the main window: the ghostty surface reports
// `mouseDownCanMoveWindow`, so background-dragging turns every text-selection drag inside a
// terminal into a window move. Dragging belongs to the explicit WindowDragGesture strips.
