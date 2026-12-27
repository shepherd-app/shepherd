import SwiftUI
import ShepherdUI

extension SidebarListRow {
    @MainActor public func disclosure(toggle: @escaping (String) -> Void) -> SHSidebarRow.Fold? {
        fold.map { fold in SHSidebarRow.Fold(open: fold.open) { toggle(fold.key) } }
    }
}

/// Install the chevron and its named VoiceOver action outside the primary row control.
public struct SentFoldAction: ViewModifier {
    private let fold: SHSidebarRow.Fold?

    public init(fold: SHSidebarRow.Fold?) {
        self.fold = fold
    }

    public func body(content: Content) -> some View {
        if let fold {
            content.modifier(fold)
        } else {
            content
        }
    }
}
