import SwiftUI

/// The Changes pane's measures (ChangesStates › Toolbar).
public enum SHChangesMetrics {
    #if os(macOS)
    /// The Mac pane's (the boards' `.gch-tb` 40, `.gch-cmp` 30, `.gch-send` 46, `.gch-flist` 248).
    public static let compareHeight: CGFloat = 30
    #else
    public static let compareHeight: CGFloat = 32
    #endif
    public static let toolbarHeight: CGFloat = 40
    public static let sendBarHeight: CGFloat = 46
    public static let fileListWidth: CGFloat = 248
    public static let scopeButtonRadius: CGFloat = 7
    public static let toolbarIcon: CGFloat = 28
    /// The Mac scope button's glyph and chevron.
    public static let scopeGlyph: CGFloat = 13
    public static let compareArrow: CGFloat = 11
    /// The Mac file list's comment glyph and a row's meta line.
    public static let fileListGlyph: CGFloat = 10
    public static let fileListMeta: CGFloat = 16
    public static let compareLeading: CGFloat = SH.Space.xl
    public static let compareTrailing: CGFloat = 14
    public static let scopeChevron: CGFloat = 9
}

/// What the toolbar's scope button names (ScopeMenu): its glyph by scope.
public enum SHChangesScopeGlyph: Sendable {
    case lastTurn, uncommitted, staged, commits, branch, pullRequest, reference

    public var systemImage: String {
        switch self {
        case .lastTurn: "clock.arrow.circlepath"
        case .uncommitted: "pencil"
        case .staged: "tray"
        case .commits: "smallcircle.filled.circle"
        case .branch: SHGlyph.gitBranch.symbolName
        case .pullRequest: "arrow.triangle.pull"
        case .reference: "number"
        }
    }
}

/// The scope button (ChangesToolbar): the scope's glyph, its name and a chevron. It opens the scope
/// menu (⌘E).
public struct SHScopeButton: View {
    let title: String
    let glyph: SHChangesScopeGlyph
    let isOpen: Bool
    let action: () -> Void

    public init(title: String, glyph: SHChangesScopeGlyph, isOpen: Bool, action: @escaping () -> Void) {
        self.title = title
        self.glyph = glyph
        self.isOpen = isOpen
        self.action = action
    }

    public var body: some View {
        let sh = Color.sh
        // The boards' `.gch-scope`: no line, 28pt at radius 7, the glyph, the scope in 500 and a chevron; selected while open.
        Button(action: action) {
            HStack(spacing: SH.Space.s) {
                Image(systemName: glyph.systemImage).font(.system(size: SHChangesMetrics.scopeGlyph, weight: .regular)).foregroundStyle(sh.textPrimary)
                Text(title).font(.sh(.ui, weight: .medium)).foregroundStyle(sh.textPrimary).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: SHChangesMetrics.scopeChevron, weight: .semibold)).foregroundStyle(sh.textTertiary)
            }
            .padding(.horizontal, SH.Space.m)
            .frame(height: SH.Height.controlM)
            .background(isOpen ? sh.bgSelected : .clear, in: RoundedRectangle(cornerRadius: SHChangesMetrics.scopeButtonRadius))
            .contentShape(RoundedRectangle(cornerRadius: SHChangesMetrics.scopeButtonRadius))
        }
        .buttonStyle(.shRow(radius: SHChangesMetrics.scopeButtonRadius))
        .fixedSize()
        .help("What to compare (⌘E)")
        .accessibilityLabel("Compare: \(title)")
        .accessibilityHint("Chooses what the pane compares")
    }
}

/// "2 of 5 viewed" (ChangesToolbar).
public struct SHViewedPill: View {
    let viewed: Int
    let total: Int

    public init(viewed: Int, total: Int) {
        self.viewed = viewed
        self.total = total
    }

    public var body: some View {
        let sh = Color.sh
        // The boards' `.gch-vwd`: "2 of 5 viewed" in `caption` and `textTertiary`.
        Text("\(viewed) of \(total) viewed")
            .font(.sh(.caption))
            .foregroundStyle(sh.textTertiary)
            .contentTransition(.numericText())
            .lineLimit(1)
            .fixedSize()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(viewed) of \(total) files viewed")
    }
}

/// The compare row (CompareRow): 32pt on `bgBase`. Head → base in mono 11.5, the base as a picker
/// when the scope has one (Branch), or for a turn "The agent’s last turn" with its times and the
/// message that started it (ChangesLastTurn); then a trailing note in mono 10.5 ("merge base
/// 3f2a91c").
public struct SHCompareRow: View {
    public enum Lead: Equatable, Sendable {
        case compare(head: String, base: String)
        /// "The agent’s last turn", "3:07–3:11 PM · after “Wrap errors with context”".
        case turn(title: String, detail: String)
        /// A branch's working tree, compared with no other branch (BaseSyncMacDirty): "nightly", "working tree".
        case branch(String)
    }

    /// A word at the row's end (BaseSyncMacDirty, BaseSyncMacCompare): "Compare with…" with the picker's chevron, "Back to uncommitted".
    public struct Action {
        let title: String
        let picks: Bool
        let isOpen: Bool
        let perform: () -> Void

        public init(_ title: String, picks: Bool = false, isOpen: Bool = false, perform: @escaping () -> Void) {
            self.title = title
            self.picks = picks
            self.isOpen = isOpen
            self.perform = perform
        }
    }

    let lead: Lead
    let note: String?
    let pickBase: (() -> Void)?
    let pickerOpen: Bool
    let action: Action?

    public init(_ lead: Lead, note: String?, pickerOpen: Bool = false, action: Action? = nil, pickBase: (() -> Void)? = nil) {
        self.action = action
        self.lead = lead
        self.note = note
        self.pickerOpen = pickerOpen
        self.pickBase = pickBase
    }

    public init(head: String, base: String, note: String?, pickerOpen: Bool = false, pickBase: (() -> Void)?) {
        self.init(.compare(head: head, base: base), note: note, pickerOpen: pickerOpen, pickBase: pickBase)
    }

    public var body: some View {
        let sh = Color.sh
        #if os(macOS)
        // The boards' `.gch-cmp`: 30pt, head → base in 12 mono (the head in `textPrimary`), the base a picker, and a note at the end.
        HStack(spacing: SH.Space.m) {
            switch lead {
            case .compare(let head, let base):
                Text(head).font(.shMono(SHTextStyle.caption.size)).foregroundStyle(sh.textPrimary).lineLimit(1).truncationMode(.middle)
                Image(systemName: "arrow.right").font(.shSans(SHChangesMetrics.compareArrow)).foregroundStyle(sh.textTertiary)
                    .accessibilityLabel("against")
                if let pickBase {
                    Button(action: pickBase) {
                        HStack(spacing: SH.Space.xs) {
                            Text(base).font(.shMono(SHTextStyle.caption.size)).foregroundStyle(sh.textPrimary).lineLimit(1)
                            Image(systemName: "chevron.down").font(.system(size: SHChangesMetrics.scopeChevron, weight: .semibold)).foregroundStyle(sh.textTertiary)
                        }
                        .padding(.horizontal, SH.Space.s)
                        .frame(height: SH.Height.controlS)
                        .background(pickerOpen ? sh.bgSelected : .clear, in: RoundedRectangle(cornerRadius: SH.Radius.s))
                        .contentShape(RoundedRectangle(cornerRadius: SH.Radius.s))
                    }
                    .buttonStyle(.shRow(radius: SH.Radius.s))
                    .fixedSize()
                    .padding(.leading, -SH.Space.s)
                    .help("Compare against another branch")
                    .accessibilityLabel("Base: \(base)")
                    .accessibilityHint("Chooses what to compare against")
                } else {
                    Text(base).font(.shMono(SHTextStyle.caption.size)).foregroundStyle(sh.textPrimary).lineLimit(1).truncationMode(.middle)
                }
            case .turn(let title, let detail):
                Text(title).font(.sh(.ui, weight: .medium)).foregroundStyle(sh.textPrimary).lineLimit(1).fixedSize()
                Text(detail).font(.sh(.caption)).foregroundStyle(sh.textTertiary).lineLimit(1).truncationMode(.tail)
            case .branch(let name):
                Text(name).font(.shMono(SHTextStyle.caption.size)).foregroundStyle(sh.textPrimary).lineLimit(1).truncationMode(.middle)
            }
            if let note {
                Text(note).font(.sh(.caption)).foregroundStyle(sh.textTertiary).lineLimit(1)
            }
            Spacer(minLength: SH.Space.m)
            if let action {
                Button(action: action.perform) {
                    HStack(spacing: SH.Space.xs) {
                        Text(action.title).font(.sh(.caption, weight: .medium)).foregroundStyle(sh.textPrimary).lineLimit(1)
                        if action.picks {
                            Image(systemName: "chevron.down").font(.system(size: SHChangesMetrics.scopeChevron, weight: .semibold)).foregroundStyle(sh.textTertiary)
                                .accessibilityHidden(true)
                        }
                    }
                    .padding(.horizontal, SH.Space.s)
                    .frame(height: SH.Height.controlS)
                    .background(action.isOpen ? sh.bgSelected : .clear, in: RoundedRectangle(cornerRadius: SH.Radius.s))
                    .contentShape(RoundedRectangle(cornerRadius: SH.Radius.s))
                }
                .buttonStyle(.shRow(radius: SH.Radius.s))
                .fixedSize()
                .padding(.trailing, -SH.Space.s)
            }
        }
        .foregroundStyle(sh.textSecondary)
        .padding(.leading, SHChangesMetrics.compareLeading)
        .padding(.trailing, SHChangesMetrics.compareTrailing)
        .frame(height: SHChangesMetrics.compareHeight)
        #else
        HStack(spacing: SH.Space.m) {
            switch lead {
            case .compare(let head, let base):
                Text(head).font(.sh(.mono)).foregroundStyle(sh.textSecondary).lineLimit(1).truncationMode(.middle)
                Image(systemName: "arrow.right").font(.sh(.micro)).foregroundStyle(sh.textTertiary)
                    .accessibilityLabel("against")
                if let pickBase {
                    Button(action: pickBase) {
                        HStack(spacing: 5) {
                            Text(base).font(.sh(.mono)).foregroundStyle(sh.textPrimary).lineLimit(1)
                            Image(systemName: "chevron.down").font(.system(size: 7, weight: .semibold)).foregroundStyle(sh.textTertiary)
                        }
                        .padding(.horizontal, SH.Space.s)
                        .frame(height: 22)
                        .background(pickerOpen ? sh.bgSelected : .clear, in: RoundedRectangle(cornerRadius: 5))
                        .contentShape(RoundedRectangle(cornerRadius: 5))
                    }
                    .buttonStyle(.shRow(radius: 5))
                    .fixedSize()
                    .help("Compare against another branch")
                    .accessibilityLabel("Base: \(base)")
                    .accessibilityHint("Chooses what to compare against")
                } else {
                    Text(base).font(.sh(.mono)).foregroundStyle(sh.textPrimary).lineLimit(1).truncationMode(.middle)
                }
            case .turn(let title, let detail):
                Image(systemName: SHChangesScopeGlyph.lastTurn.systemImage).font(.system(size: 10, weight: .medium))
                    .foregroundStyle(sh.textSecondary)
                Text(title).font(.shSans(12)).foregroundStyle(sh.textSecondary).lineLimit(1).fixedSize()
                Text(detail).font(.shMono(11)).foregroundStyle(sh.textTertiary).lineLimit(1).truncationMode(.tail)
            case .branch(let name):
                Text(name).font(.sh(.mono)).foregroundStyle(sh.textPrimary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: SH.Space.m)
            if let note {
                Text(note).font(.shMono(10.5)).foregroundStyle(sh.textTertiary).lineLimit(1)
            }
            if let action { Button(action.title, action: action.perform).buttonStyle(.shLink).fixedSize() }
        }
        .padding(.horizontal, SH.Space.l)
        .frame(height: SHChangesMetrics.compareHeight)
        .background(sh.bgBase)
        .overlay(alignment: .bottom) { SHHairline() }
        #endif
    }
}

// MARK: File list

/// The maximized pane's file list (ChangesWide): "5 FILES" with the scope's diff stat over a row
/// per file: its status letter, the filename in semibold mono over its directory, and its stat
/// over its comment count or a viewed check. The current file has the selected fill.
public struct SHChangesFileList: View {
    public struct Item: Identifiable, Equatable, Sendable {
        public let id: String
        public let path: String
        public let status: SHFileStatus
        public let added: Int
        public let removed: Int
        public let comments: Int
        public let isViewed: Bool

        public init(id: String, path: String, status: SHFileStatus, added: Int, removed: Int, comments: Int = 0, isViewed: Bool = false) {
            self.id = id
            self.path = path
            self.status = status
            self.added = added
            self.removed = removed
            self.comments = comments
            self.isViewed = isViewed
        }
    }

    let items: [Item]
    let added: Int
    let removed: Int
    let selection: Item.ID?
    let onSelect: (Item.ID) -> Void

    public init(_ items: [Item], added: Int, removed: Int, selection: Item.ID?, onSelect: @escaping (Item.ID) -> Void) {
        self.items = items
        self.added = added
        self.removed = removed
        self.selection = selection
        self.onSelect = onSelect
    }

    /// The boards' `.gch-flist`: 248 wide with a line at its end, "5 files +200 −8" over two-line rows (8pt radius, 2 apart).
    public var body: some View {
        let sh = Color.sh
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: SH.Space.s) {
                Text("\(items.count) file\(items.count == 1 ? "" : "s")")
                    .font(.sh(.title))
                    .foregroundStyle(sh.textPrimary)
                    .padding(.trailing, SH.Space.xs)
                    .accessibilityAddTraits(.isHeader)
                SHDiffStat(added: added, removed: removed, font: .sh(.caption, weight: .regular))
            }
            .padding(.horizontal, SH.Space.m)
            .padding(.bottom, SH.Space.m)
            ScrollView {
                LazyVStack(spacing: SH.Space.xxs) {
                    ForEach(items) { item in
                        SHChangesFileRow(item: item, selected: item.id == selection) { onSelect(item.id) }
                            .equatable()
                    }
                }
            }
            .scrollIndicators(.hidden)
        }
        .padding(.horizontal, SH.Space.m)
        .padding(.vertical, SH.Space.l - SH.Space.xxs)
        .frame(width: SHChangesMetrics.fileListWidth, alignment: .leading)
        .background(SHPaneSurface.fill)
        .overlay(alignment: .trailing) { SHHairline(.vertical) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Changed files")
    }
}

private struct SHChangesFileRow: View, Equatable {
    let item: SHChangesFileList.Item
    let selected: Bool
    let action: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.item == rhs.item && lhs.selected == rhs.selected }

    /// The boards' `.gch-lr`: the name in 13 (500 while selected, `textTertiary` once viewed) and its stat, the folder in 12 under
    /// it with the comment count at the end.
    var body: some View {
        let _ = SHRenderProbe.tick("review.fileRow")
        let sh = Color.sh
        let (directory, name) = SHFileHeader.split(item.path)
        Button(action: action) {
            VStack(alignment: .leading, spacing: SH.Space.xxs / 2) {
                HStack(alignment: .firstTextBaseline, spacing: SH.Space.s) {
                    Text(name)
                        .font(.sh(.ui, weight: selected ? .medium : .regular))
                        .foregroundStyle(item.isViewed ? sh.textTertiary : sh.textPrimary)
                        .lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    SHDiffStat(added: item.added, removed: item.removed, font: .sh(.caption, weight: .regular), hidesZero: true)
                }
                HStack(spacing: SH.Space.m) {
                    Text(String(directory.dropLast()))
                        .font(.sh(.caption)).foregroundStyle(sh.textTertiary)
                        .lineLimit(1).truncationMode(.head)
                    Spacer(minLength: 0)
                    if item.comments > 0 {
                        HStack(spacing: SH.Space.xxs + 1) {
                            Image(systemName: "bubble.left").font(.system(size: SHChangesMetrics.fileListGlyph))
                            Text("\(item.comments)").font(.sh(.caption))
                        }
                        .foregroundStyle(sh.textSecondary)
                    }
                }
                .frame(minHeight: SHChangesMetrics.fileListMeta)
            }
            .padding(.horizontal, SH.Space.m)
            .padding(.vertical, SH.Space.s + SH.Space.xxs / 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.shRow(selected: selected, radius: SH.Radius.m))
        .help(item.path)
        .accessibilityLabel("\(name), \(item.status.label), \(item.added) added, \(item.removed) removed"
                            + (item.comments > 0 ? ", \(item.comments) comments" : "") + (item.isViewed ? ", viewed" : ""))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
