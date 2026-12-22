import SwiftUI

// The sidebar organized by project (Sidebar — Projects: SidebarTree, SidebarProjects,
// SidebarProjectsHosts): a folder row per project with its threads under it, and the Projects
// header with its +.

/// How the sidebar lists threads under the destinations (Settings ▸ Appearance ▸ Organize by).
public enum SHSidebarStyle: String, CaseIterable, Identifiable, Sendable {
    /// Needs you, then Recents: every kind, newest first. The default.
    case activity
    /// A folder for each project with its threads inside.
    case projects

    public var id: Self { self }

    public var title: String {
        switch self {
        case .activity: "Activity"
        case .projects: "Spaces"
        }
    }
}

/// The project tree's own measures (SidebarTree › Tree rows). Row heights follow `SHDensity`.
public enum SHProjectMetrics {
    /// The chevron's slot (the boards' 16pt `.lead`), and the chevron in it.
    public static let chevronSlot: CGFloat = 16
    public static let chevron: CGFloat = 9
    /// The folder glyph.
    public static let folder: CGFloat = 14
    /// The gap between a space row's chevron slot, folder slot, name and count (ProjectLead-AddsSpace: 8pt).
    public static let gap: CGFloat = 8
    /// Between this mode's rows and headers (`--space-xxs`).
    public static let listSpacing: CGFloat = 2
    /// The + and ··· circles a hovered project row shows, 2pt apart, and their glyphs.
    public static let action: CGFloat = 20
    public static let actionGap: CGFloat = 2
    public static let actionGlyph: CGFloat = 11
    /// The rolled-up dot's gap to the count.
    public static let rollupGap: CGFloat = 5
    /// The Projects header's + glyph.
    public static let addGlyph: CGFloat = 10
    /// A project being dragged, in place while the line marks where it lands.
    public static let draggedOpacity: Double = 0.55
}

extension SHDensity {
    /// A space row sits as far in as a thread row.
    public var projectRowLeading: CGFloat { sidebarRowPadding }
    /// A thread row inside a space: 26pt in (the boards' `.row.nest`), short of the space's name.
    public var treeChildLeading: CGFloat { SHSidebarMetrics.sentLeading }
}

// MARK: Project row

/// What a collapsed project says about the threads inside it: something waits on you, something
/// runs, or neither.
public enum SHProjectRollup: Equatable, Sendable {
    case quiet
    case running
    case waiting
}

/// A project in the tree (SidebarTree, `SHProjectRow`): a chevron (right while collapsed, down
/// while open), a folder, the name in the row font at medium, and the count in mono 10.5
/// `textTertiary`. Collapsed, the count rolls up what is inside: a glowing lantern dot and the
/// count in `lanternText` while something waits on you, a running dot while something runs.
/// Hovered, the count gives way to + (a thread in this project) and ··· (the project menu), 20pt
/// circles, built only while hovered (a long name gives them its tail while they show). The
/// density's height, radius 8, `bgHover` under the pointer. A tap toggles; interaction beyond the
/// row (⌥-click, drag, the context menu) is the caller's. Compared without its actions.
public struct SHProjectRow<MenuContent: View>: View, Equatable {
    public typealias Rollup = SHProjectRollup

    let name: String
    let count: Int
    let expanded: Bool
    let rollup: Rollup
    let dimmed: Bool
    let missing: Bool
    let pinned: Bool
    let hovered: Bool
    let toggle: () -> Void
    let newThread: (() -> Void)?
    let menu: () -> MenuContent
    @Environment(\.shDensity) private var density
    @State private var pointer = false

    /// `newThread` nil leaves the + out (a host that can't take one); `dimmed` is a project on
    /// a host that is not connected. `hovered` draws it hovered whatever the pointer does (the
    /// board's hover sample). `missing` is a space whose folder is gone: a `failed` cross in place
    /// of the folder and "missing" in place of the count. `pinned` draws the outline pin after the name.
    public init(_ name: String, count: Int, expanded: Bool, rollup: Rollup = .quiet, dimmed: Bool = false, missing: Bool = false,
                pinned: Bool = false,
                hovered: Bool = false,
                toggle: @escaping () -> Void, newThread: (() -> Void)?, @ViewBuilder menu: @escaping () -> MenuContent) {
        self.name = name
        self.count = count
        self.expanded = expanded
        self.rollup = rollup
        self.dimmed = dimmed
        self.missing = missing
        self.pinned = pinned
        self.hovered = hovered
        self.toggle = toggle
        self.newThread = newThread
        self.menu = menu
    }

    public nonisolated static func == (a: SHProjectRow, b: SHProjectRow) -> Bool {
        a.name == b.name && a.count == b.count && a.expanded == b.expanded && a.rollup == b.rollup && a.dimmed == b.dimmed
            && a.missing == b.missing && a.pinned == b.pinned && a.hovered == b.hovered && (a.newThread == nil) == (b.newThread == nil)
    }

    public var body: some View {
        let _ = SHRenderProbe.tick("sidebar.project")
        let sh = Color.sh
        let hovering = pointer || hovered
        // The boards' `.row.space`: the chevron in the 16pt lead slot, the name at medium, the count.
        HStack(spacing: SHProjectMetrics.gap) {
            Image(systemName: "chevron.right")
                .font(.system(size: SHProjectMetrics.chevron, weight: .semibold))
                .foregroundStyle(sh.textSecondary)
                .rotationEffect(.degrees(expanded ? 90 : 0))
                .shAnimation(.disclosure, value: expanded)
                .frame(width: SHProjectMetrics.chevronSlot)
            Text(name)
                .font(density.rowTitleFont(weight: .medium))
                .foregroundStyle(missing ? sh.textTertiary : sh.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
            if pinned {
                SHGlyph.pin.image
                    .font(.system(size: SHProjectMetrics.chevron, weight: .medium))
                    .foregroundStyle(sh.textTertiary)
                    .accessibilityHidden(true)
            }
            Spacer(minLength: SH.Space.xs)
            ZStack(alignment: .trailing) {
                if hovering, !dimmed {
                    actions
                } else {
                    summary
                }
            }
        }
        .padding(.leading, density.projectRowLeading)
        .padding(.trailing, density.sidebarRowPadding)
        .frame(maxWidth: .infinity, minHeight: density.rowHeight, alignment: .leading)
        .shRowBackground(selected: false, hovering: hovering, radius: SH.Radius.s)
        .contentShape(RoundedRectangle(cornerRadius: SH.Radius.s))
        .onTapGesture(perform: toggle)
        .onHover { pointer = $0 }
        .shAnimation(.hover, value: hovering)
        .opacity(dimmed ? SHListMetrics.dimmedOpacity : 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(expanded ? "expanded" : "collapsed")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, toggle)
        .accessibilityAction(named: "New thread in \(name)") { newThread?() }
    }

    private var accessibilityLabel: String {
        var parts = [name, count == 1 ? "1 thread" : "\(count) threads"]
        if missing { parts.append("folder missing") }
        if pinned { parts.append("pinned") }
        if !expanded {
            switch rollup {
            case .waiting: parts.append("needs you")
            case .running: parts.append("running")
            case .quiet: break
            }
        }
        return parts.joined(separator: ", ")
    }

    /// The count, rolled up while collapsed.
    @ViewBuilder private var summary: some View {
        HStack(spacing: SHProjectMetrics.rollupGap) {
            if missing {
                Text("missing").font(.sh(.caption)).foregroundStyle(Color.sh.failed).lineLimit(1).fixedSize()
            }
            // The boards draw a Space row as its count alone (ProjectLead-AddsSpace): the rollup is said to VoiceOver in the row's
            // label ("needs you", "running") but draws no dot.
            if count > 0 {
                Text("\(count)")
                    .font(.sh(.caption))
                    .foregroundStyle(Color.sh.textTertiary)
                    .monospacedDigit()
                    .shContentTransition(.numeric())
            }
        }
        .shAnimation(.content, value: count)
        .shAnimation(.content, value: rollup)
    }

    /// + and ···, built only while hovered.
    private var actions: some View {
        HStack(spacing: SHProjectMetrics.actionGap) {
            if let newThread {
                Button(action: newThread) {
                    Image(systemName: "plus").font(.system(size: SHProjectMetrics.actionGlyph, weight: .medium))
                }
                .buttonStyle(.shIcon(size: SHProjectMetrics.action))
                .shHelp("New thread in \(name)")
                .accessibilityLabel("New thread in \(name)")
            }
            Menu(content: menu) {
                Image(systemName: "ellipsis").font(.system(size: SHProjectMetrics.actionGlyph, weight: .medium))
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(.shIcon(size: SHProjectMetrics.action))
            .fixedSize()
            .accessibilityLabel("More for \(name)")
        }
    }
}

// MARK: Projects header

/// A tree section's header (SidebarTree): its title in Geist 11.5 medium `textTertiary`, spaced like
/// Needs you and Recents. Two kinds:
///
/// - **Projects** (ProjectLead-AddsSpace): an 18pt `+` circle that opens New project.
/// - **Spaces**: the folder tree's header. The board draws no `+` here, so a Space header shows an
///   18pt `+` menu only while a Space is hidden from the sidebar (bring it back); otherwise it is the title alone.
///   Adding a Space stays in Settings ▸ Spaces and the existing menus.
public struct SHProjectsHeader<MenuContent: View>: View, Equatable {
    let title: String
    let menu: (() -> MenuContent)?
    let add: (() -> Void)?
    let addLabel: String
    let hasMenu: Bool
    @Environment(\.shDensity) private var density

    /// A header whose `+` opens `menu` (the Spaces header's hidden-space list).
    public init(_ title: String = "Spaces", hasMenu: Bool = true, @ViewBuilder menu: @escaping () -> MenuContent) {
        self.title = title
        self.menu = menu
        self.add = nil
        self.addLabel = ""
        self.hasMenu = hasMenu
    }

    public nonisolated static func == (a: SHProjectsHeader, b: SHProjectsHeader) -> Bool {
        a.title == b.title && a.hasMenu == b.hasMenu && a.addLabel == b.addLabel && (a.add == nil) == (b.add == nil)
    }

    public var body: some View {
        // The boards' `.grp`: 28pt, 10pt below what is above, the title in `caption` medium, a 20pt + at its end.
        HStack(spacing: SH.Space.s) {
            Text(title)
                .font(.sh(.caption, weight: .medium))
                .foregroundStyle(Color.sh.textTertiary)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: SH.Space.xs)
            if let add {
                Button(action: add) {
                    Image(systemName: "plus").font(.system(size: SHProjectMetrics.addGlyph, weight: .medium))
                }
                .buttonStyle(.shIcon(size: SHSidebarMetrics.sectionAction, tint: .sh.textTertiary))
                .shHelp(addLabel)
                .accessibilityLabel(addLabel)
            } else if let menu, hasMenu {
                Menu(content: menu) {
                    Image(systemName: "plus").font(.system(size: SHProjectMetrics.addGlyph, weight: .medium))
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(.shIcon(size: SHSidebarMetrics.sectionAction, tint: .sh.textTertiary))
                .fixedSize()
                .shHelp("Hidden spaces")
                .accessibilityLabel("Hidden spaces")
            }
        }
        .padding(.horizontal, density.sidebarRowPadding)
        .frame(maxWidth: .infinity, minHeight: density.rowHeight, alignment: .leading)
        .padding(.top, density.sidebarHeaderTop)
    }
}

extension SHProjectsHeader where MenuContent == EmptyView {
    /// The Projects header: a `+` that runs `add`.
    public init(_ title: String, addLabel: String = "New project", add: @escaping () -> Void) {
        self.title = title
        self.addLabel = addLabel
        self.menu = nil
        self.add = add
        self.hasMenu = false
    }
}
