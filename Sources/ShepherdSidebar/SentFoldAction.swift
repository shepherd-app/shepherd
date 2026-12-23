import SwiftUI

/// A sender's chevron as a named VoiceOver action: the row is one element, so its button isn't reachable on its own.
public struct SentFoldAction: ViewModifier {
    private let fold: SidebarFold?
    private let toggle: @MainActor (String) -> Void

    public init(fold: SidebarFold?, toggle: @escaping @MainActor (String) -> Void) {
        self.fold = fold
        self.toggle = toggle
    }

    public func body(content: Content) -> some View {
        if let fold {
            content.accessibilityAction(named: fold.open ? "Hide threads it started" : "Show threads it started") { toggle(fold.key) }
        } else {
            content
        }
    }
}
