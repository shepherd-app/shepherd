import ShepherdUI
import SwiftUI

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
