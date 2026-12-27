import SwiftUI
import ShepherdUI

/// Same whole-row disclosure as a thread group, indented under its lead.
public struct SidebarPastWork: View {
    private let fold: SidebarFold
    private let count: Int
    private let toggle: () -> Void

    public init(_ fold: SidebarFold, count: Int, toggle: @escaping () -> Void) {
        self.fold = fold
        self.count = count
        self.toggle = toggle
    }

    public var body: some View {
        Button(action: toggle) {
            SHSidebarAutomationRow("Past work", word: String(count), expanded: fold.open,
                                   symbol: SHGlyph.threadGroup.symbolName, folds: "threads", toggle: toggle)
        }
        .buttonStyle(.plain)
        .padding(.leading, SHSidebarMetrics.branchIndent)
        .accessibilityLabel("Past work, \(count)")
        .accessibilityValue(fold.open ? "Expanded" : "Collapsed")
    }
}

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
