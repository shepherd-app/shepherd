import SwiftUI

extension SHSidebarMetrics {
    public static let sectionChevron: CGFloat = 9
    /// A header's trailing plus: the boards' 20pt `.grp .r .ib`.
    public static let sectionAction: CGFloat = 20
    /// The touch boards set a header's text 1.5pt higher in its 22pt box than the font's line puts it (DuoOpenOverview's `.gduo-sh`, measured on
    /// the board and on the Duo and iPad), so the app's text lifts by it and the header keeps its height.
    public static let touchHeaderLift: CGFloat = 1.5
    public static let sectionPulse: CGFloat = 5
    public static let sectionCountFont: CGFloat = 10.5
}

/// A list's header (the boards' `.grp`): the title in `caption` medium and its count in `caption`,
/// both `textTertiary`, 28pt tall and 10pt below what is above. The title and count are one button
/// that folds the list; a folded list shows a trailing chevron. Done's Mark all seen is a separate
/// text button, so it never folds the list; a chip ("New project") is a trailing plus.
public struct SHSidebarSectionHeader: View {
    public struct NamedAction {
        let title: String
        let action: () -> Void

        public init(title: String, action: @escaping () -> Void) {
            self.title = title
            self.action = action
        }
    }

    let title: String
    /// nil for a list that wasn't read (no number to give).
    let count: Int?
    let isExpanded: Bool
    let attention: Bool
    let pulse: Bool
    let toggle: () -> Void
    let markAllSeen: (() -> Void)?
    /// A trailing action ("New project"), drawn as a plus with the title as its tip.
    let chip: (title: String, action: () -> Void)?
    /// A trailing text button that opens somewhere else ("Answer in Needs you" on the iPhone), set like Mark all seen.
    let textAction: (title: String, action: () -> Void)?
    /// What VoiceOver offers on the header besides its press (the moves of the header's menu).
    let namedActions: [NamedAction]
    @Environment(\.shDensity) private var density
    @Environment(\.shSidebarRoomy) private var roomy
    @Environment(\.shSidebarCard) private var card
    @Environment(\.dynamicTypeSize) private var typeSize

    public init(_ title: String, count: Int?, isExpanded: Bool, attention: Bool = false, pulse: Bool = false,
                toggle: @escaping () -> Void, markAllSeen: (() -> Void)? = nil, chip: (title: String, action: () -> Void)? = nil,
                textAction: (title: String, action: () -> Void)? = nil, namedActions: [NamedAction] = []) {
        self.title = title
        self.count = count
        self.isExpanded = isExpanded
        self.attention = attention
        self.pulse = pulse
        self.toggle = toggle
        self.markAllSeen = markAllSeen
        self.chip = chip
        self.textAction = textAction
        self.namedActions = namedActions
    }

    /// The touch boards' header: Needs you in `lanternText`, the others' titles in `textSecondary` over their counts in `textTertiary`
    /// (DuoOpenOverview); the Mac's are `textTertiary`.
    private var titleColor: Color {
        #if os(iOS)
        attention ? Color.sh.lanternText : Color.sh.textSecondary
        #else
        Color.sh.textTertiary
        #endif
    }

    private var countColor: Color {
        #if os(iOS)
        attention ? Color.sh.lanternText : Color.sh.textTertiary
        #else
        Color.sh.textTertiary
        #endif
    }

    private var lift: CGFloat {
        #if os(iOS)
        SHSidebarMetrics.touchHeaderLift
        #else
        0
        #endif
    }

    public var body: some View {
        let _ = SHRenderProbe.tick("sidebar.header")
        // From the accessibility sizes the header's actions go under its title instead of off the edge.
        let adaptive = typeSize.shAdaptiveLayout(spacing: SH.Space.s)
        adaptive {
            Button(action: toggle) {
                HStack(spacing: SH.Space.s) {
                    Text(title)
                        .font(.sh(.caption, weight: .medium))
                        .foregroundStyle(titleColor)
                        .lineLimit(1)
                        .fixedSize()
                    if let count {
                        Text("\(count)")
                            .font(.sh(.caption))
                            .foregroundStyle(countColor)
                            .monospacedDigit()
                            .shContentTransition(.numeric())
                            .shAnimation(.content, value: count)
                            .fixedSize()
                    }
                    // A folded Working list still says something works.
                    if pulse && !isExpanded {
                        SHLayerGlowDot(color: .sh.running)
                            .frame(width: SHSidebarMetrics.sectionPulse, height: SHSidebarMetrics.sectionPulse)
                            .accessibilityHidden(true)
                    }
                    Spacer(minLength: 0)
                    if !isExpanded {
                        Image(systemName: "chevron.right")
                            .font(.system(size: SHSidebarMetrics.sectionChevron, weight: .semibold))
                            .foregroundStyle(Color.sh.textTertiary)
                            .accessibilityHidden(true)
                    }
                }
                #if os(iOS)
                .frame(maxWidth: .infinity, minHeight: SHSidebarMetrics.touchHeaderText)
                #else
                .frame(maxWidth: .infinity, minHeight: max(SHSidebarMetrics.rowHeight(density), SH.Height.controlS))
                #endif
                .contentShape(Rectangle())
            }
            .buttonStyle(SHPlainPressStyle())
            .accessibilityLabel("\(title)\(count.map { ", \($0)" } ?? ""), \(isExpanded ? "expanded" : "collapsed")\(pulse && !isExpanded ? ", running" : "")")
            .accessibilityAddTraits(.isHeader)
            .accessibilityActions {
                ForEach(namedActions, id: \.title) { action in Button(action.title, action: action.action) }
            }
            if let chip {
                Button(action: chip.action) { Image(systemName: "plus") }
                    .buttonStyle(.shIcon(size: SHSidebarMetrics.sectionAction, pressSize: SH.Height.controlS))
                    .shHelp(chip.title)
                    .accessibilityLabel(chip.title)
            }
            if let markAllSeen {
                Button(action: markAllSeen) {
                    Text("Mark all seen")
                        .font(.sh(.caption))
                        .foregroundStyle(.sh.textSecondary)
                        .fixedSize()
                        .frame(minHeight: SH.Height.controlS)
                        .contentShape(Rectangle())
                }
                .buttonStyle(SHPlainPressStyle())
                .accessibilityLabel("Mark all seen")
                .help("Move finished threads to Recents")
            }
            if let textAction {
                Button(action: textAction.action) {
                    Text(textAction.title)
                        .font(.sh(.caption))
                        .foregroundStyle(.sh.textTertiary)
                        .fixedSize()
                        .frame(minHeight: SH.Height.controlS)
                        .contentShape(Rectangle())
                }
                .buttonStyle(SHPlainPressStyle())
                .accessibilityLabel(textAction.title)
            }
        }
        .padding(.horizontal, density.sidebarRowPadding(card: card))
        .padding(.top, (roomy ? SHSidebarMetrics.padHeaderTop : density.sidebarHeaderTop) - lift)
        .padding(.bottom, (roomy ? SH.Space.xs : 0) + lift)
    }
}
