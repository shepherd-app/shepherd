import SwiftUI

// The sidebar destinations' shared frame (NavAutomations, NavHosts, and the other destination
// boards): the page header with its primary button, a table's columns, and a section label. Plain
// values in; what a button does is the caller's.

/// The destination pages' own measures.
public enum SHPageMetrics {
    /// The page header (the thread toolbar is 44).
    public static let headerHeight: CGFloat = 52
    public static let headerLeading: CGFloat = SH.Space.xxl
    public static let headerTrailing: CGFloat = SH.Space.xl
    /// Between the header's items.
    public static let headerSpacing: CGFloat = SH.Space.l
    /// Between a table's columns, and between cards.
    public static let columnGap: CGFloat = SH.Space.xl
    /// Above and below a table row's content.
    public static let rowVertical: CGFloat = SH.Space.l
    /// A dot beside a status or outcome.
    public static let dot: CGFloat = 6
}

/// A destination page's header: the title, an optional subtitle ("3 hosts · 1 offline"), then
/// the trailing controls (a filter, the page's one primary button), on the window's background
/// with a hairline beneath. As the thread toolbar (`SHThreadToolbar`): a sidebar button leads
/// while the sidebar is not docked, `leadingInset` clears the window controls, and its empty area
/// drags the window. An `accessory` sits right after the title, before the subtitle: a page's tabs (Fleet's Macs and Check).
public struct SHPageHeader<Accessory: View, Trailing: View>: View {
    let title: String
    let subtitle: String?
    let leadingInset: CGFloat
    let sidebar: (() -> Void)?
    let sidebarLabel: String
    let sidebarShortcut: String?
    let rule: Bool
    let accessory: Accessory
    let trailing: Trailing

    public init(_ title: String, subtitle: String? = nil, leadingInset: CGFloat = 0, sidebar: (() -> Void)? = nil,
                sidebarLabel: String = "Show sidebar", sidebarShortcut: String? = nil, rule: Bool = true,
                @ViewBuilder accessory: () -> Accessory, @ViewBuilder trailing: () -> Trailing) {
        self.rule = rule
        self.accessory = accessory()
        self.title = title
        self.subtitle = subtitle
        self.leadingInset = leadingInset
        self.sidebar = sidebar
        self.sidebarLabel = sidebarLabel
        self.sidebarShortcut = sidebarShortcut
        self.trailing = trailing()
    }

    public var body: some View {
        HStack(spacing: SHPageMetrics.headerSpacing) {
            if let sidebar {
                Button(action: sidebar) { Image(systemName: "sidebar.left") }
                    .buttonStyle(.shIcon)
                    .shHelp(sidebarLabel, shortcut: sidebarShortcut)
                    .accessibilityLabel(sidebarLabel)
            }
            Text(title)
                .font(.sh(.title))
                .foregroundStyle(Color.sh.textPrimary)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            accessory
            if let subtitle {
                Text(subtitle)
                    .font(.sh(.ui, weight: .regular))
                    .foregroundStyle(Color.sh.textTertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: SH.Space.m)
            trailing
        }
        .padding(.leading, SHPageMetrics.headerLeading + leadingInset)
        .padding(.trailing, SHPageMetrics.headerTrailing)
        .frame(height: SHPageMetrics.headerHeight)
        .frame(maxWidth: .infinity)
        .background(Color.sh.bgWindow)
        .overlay(alignment: .bottom) { if rule { SHHairline() } }
        .contentShape(Rectangle())
        .shWindowDrag()
    }
}

extension SHPageHeader where Accessory == EmptyView {
    public init(_ title: String, subtitle: String? = nil, leadingInset: CGFloat = 0, sidebar: (() -> Void)? = nil,
                sidebarLabel: String = "Show sidebar", sidebarShortcut: String? = nil,
                @ViewBuilder trailing: () -> Trailing) {
        self.init(title, subtitle: subtitle, leadingInset: leadingInset, sidebar: sidebar, sidebarLabel: sidebarLabel, sidebarShortcut: sidebarShortcut,
                  accessory: { EmptyView() }, trailing: trailing)
    }
}

extension SHPageHeader where Trailing == EmptyView, Accessory == EmptyView {
    public init(_ title: String, subtitle: String? = nil, leadingInset: CGFloat = 0, sidebar: (() -> Void)? = nil) {
        self.init(title, subtitle: subtitle, leadingInset: leadingInset, sidebar: sidebar) { EmptyView() }
    }
}

/// A table's column widths: fixed points, or a share of what the fixed ones leave (the boards'
/// `2fr 76px 76px 1.15fr`). Lays its children out one per column, vertically centered; a
/// child past the last column gets no width.
public struct SHTableColumns: Layout {
    public enum Column: Equatable, Sendable {
        case fixed(CGFloat)
        case flex(CGFloat)
    }

    let columns: [Column]
    let spacing: CGFloat

    public init(_ columns: [Column], spacing: CGFloat = SHPageMetrics.columnGap) {
        self.columns = columns
        self.spacing = spacing
    }

    /// Each column's width in `total` points.
    public static func widths(_ columns: [Column], spacing: CGFloat, total: CGFloat) -> [CGFloat] {
        guard !columns.isEmpty else { return [] }
        let gaps = spacing * CGFloat(columns.count - 1)
        var fixed: CGFloat = 0, shares: CGFloat = 0
        for column in columns {
            switch column {
            case .fixed(let width): fixed += width
            case .flex(let share): shares += share
            }
        }
        let free = max(0, total - gaps - fixed)
        return columns.map { column in
            switch column {
            case .fixed(let width): width
            case .flex(let share): shares > 0 ? free * share / shares : 0
            }
        }
    }

    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let total = proposal.width ?? Self.widths(columns, spacing: spacing, total: 0).reduce(0, +)
            + spacing * CGFloat(max(0, columns.count - 1))
        let widths = Self.widths(columns, spacing: spacing, total: total)
        var height: CGFloat = 0
        for (index, subview) in subviews.enumerated() where index < widths.count {
            height = max(height, subview.sizeThatFits(ProposedViewSize(width: widths[index], height: nil)).height)
        }
        return CGSize(width: total, height: height)
    }

    public func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let widths = Self.widths(columns, spacing: spacing, total: bounds.width)
        var x = bounds.minX
        for (index, subview) in subviews.enumerated() {
            guard index < widths.count else {
                subview.place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .leading, proposal: .zero)
                continue
            }
            subview.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading,
                          proposal: ProposedViewSize(width: widths[index], height: nil))
            x += widths[index] + spacing
        }
    }
}

/// A detail pane's section label in mono caps ("PROMPT", "RECENT RUNS").
public struct SHPageSectionLabel: View {
    let title: String

    public init(_ title: String) { self.title = title }

    public var body: some View {
        Text(title)
            .shSectionLabel()
            .accessibilityAddTraits(.isHeader)
    }
}
