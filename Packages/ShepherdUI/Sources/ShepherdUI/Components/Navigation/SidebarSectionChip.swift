import SwiftUI

/// The section header under the pointer or finger while it is dragged to another place in the sidebar: its title and count on a small
/// floating card.
public struct SHSidebarSectionChip: View {
    /// Where the pointer holds it, from its top leading corner.
    public static let grab = CGSize(width: 40, height: 14)
    #if os(iOS)
    static let height: CGFloat = SH.Height.touch
    static let radius = SH.Radius.l
    static let padding = SH.Space.l
    static let style = SHTextStyle.ui
    #else
    static let height: CGFloat = 28
    static let radius = SH.Radius.m
    static let padding = SH.Space.m
    static let style = SHTextStyle.caption
    #endif

    let title: String
    let count: Int

    public init(_ title: String, count: Int) {
        self.title = title
        self.count = count
    }

    public var body: some View {
        HStack(spacing: SH.Space.s) {
            Text(title).font(.sh(Self.style, weight: .medium)).foregroundStyle(Color.sh.textPrimary)
            Text("\(count)").font(.sh(Self.style)).foregroundStyle(Color.sh.textTertiary).monospacedDigit()
        }
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, Self.padding)
        .frame(minHeight: Self.height)
        .shPopover(radius: Self.radius, line: .sh.lineSubtle)
        .accessibilityHidden(true)
    }
}

#Preview("Section chip") {
    SHSidebarSectionChip("Loops", count: 2).padding()
}
