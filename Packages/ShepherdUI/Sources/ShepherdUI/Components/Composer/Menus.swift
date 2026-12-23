import SwiftUI

// The composer's popovers (SHComposer board, "Menus"): radius 12, raised, the popover shadow,
// 28pt rows, running-tint selection. ↑↓ move, ⏎ chooses, esc closes.

/// A section label in a composer menu (SHComposer › Menus: COMMANDS, RECENT, MODEL, THINKING,
/// SPEED): mono 10 medium, uppercase, tracked 6%, `textTertiary`, with an optional trailing count
/// in mono 11 `textTertiary` ("4 of 23").
public struct SHMenuHeader: View {
    let title: String
    let trailing: String?
    let inset: CGFloat

    public init(_ title: String, trailing: String? = nil, inset: CGFloat = SH.Space.m) {
        self.title = title
        self.trailing = trailing
        self.inset = inset
    }

    public var body: some View {
        HStack(spacing: SH.Space.m) {
            #if os(macOS)
            // The boards' `.mh`: the section in 12 `textTertiary`, sentence case, its count the same.
            Text(title)
                .font(.sh(.caption))
                .foregroundStyle(.sh.textTertiary)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if let trailing {
                Text(trailing).font(.sh(.caption)).foregroundStyle(.sh.textTertiary).monospacedDigit()
            }
            #else
            Text(title)
                .font(.shMono(10, .medium))
                .textCase(.uppercase)
                .tracking(0.6)
                .foregroundStyle(.sh.textTertiary)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if let trailing {
                Text(trailing).font(.shMono(11)).foregroundStyle(.sh.textTertiary).monospacedDigit()
            }
            #endif
        }
        .padding(.horizontal, inset)
        .frame(height: SHComposerMetrics.menuHeaderHeight)
    }
}

/// Debug builds count the menu rows they draw, so tests can pin how much of a long menu a change
/// redraws (opening, filtering, scrolling, a hover). Release builds declare it too, so the test
/// targets build for the release benchmarks; it stays zero there.
@MainActor public enum SHMenuDiagnostics {
    public static var rowBodies = 0
    /// How many times a menu's list was put back at its top (`SHMenuListStartsAtTop`).
    public static var listReturns = 0
}

/// A 28pt menu row: `runningTint` while highlighted, hovering highlights it, and a click (or
/// VoiceOver's press) chooses it. It is not a `Button`: each button brings an AppKit focus-ring
/// view, and a long menu scrolls rows in and out; the field or the menu keeps keyboard focus.
struct SHMenuRow<Label: View>: View {
    let highlighted: Bool
    /// 10pt between parts; the slash menu's columns sit 12pt apart.
    var spacing: CGFloat = SHComposerMetrics.menuPartSpacing
    /// Two-line rows (the Send menu's) align their parts to the top.
    var alignment: VerticalAlignment = .center
    var padding = EdgeInsets(top: 0, leading: SH.Space.m, bottom: 0, trailing: SH.Space.m)
    var height = SHComposerMetrics.menuRowHeight
    /// The fill under the highlighted row; nil is `runningTint`, the menus' own.
    var highlight: Color? = nil
    var radius: CGFloat = SH.Radius.s
    let action: () -> Void
    let onHover: () -> Void
    @ViewBuilder let label: () -> Label

    /// The highlighted row's wash: the redesign's `bgSelected` on the Mac, `runningTint` elsewhere.
    @MainActor private static var highlightFill: Color {
        #if os(macOS)
        .sh.bgSelected
        #else
        .sh.runningTint
        #endif
    }

    var body: some View {
        #if DEBUG
        let _ = SHMenuDiagnostics.rowBodies += 1
        #endif
        HStack(alignment: alignment, spacing: spacing) { label() }
            .padding(padding)
            .frame(minHeight: height)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(highlighted ? highlight ?? Self.highlightFill : .clear, in: RoundedRectangle(cornerRadius: radius))
            .contentShape(RoundedRectangle(cornerRadius: radius))
            .onTapGesture(perform: action)
            .onHover { if $0 { onHover() } }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(highlighted ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { action() }
    }
}

/// The popover a menu sits on: its board width, or narrower when that is all the room offered
/// (a composer beside a docked pane); with no width, as wide as it is offered (the slash menu
/// spans the composer card).
struct SHMenuSurface: ViewModifier {
    let width: CGFloat?
    var padding: CGFloat = SH.Space.s

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .frame(idealWidth: width, maxWidth: width ?? .infinity)
            .shPopover()
    }
}

/// A menu's list starts at its top. While a composer menu grows from its bottom corner, the scale
/// moves its hosted scroll view's frame, and AppKit drifts the list a few points down (9pt for
/// eight rows); so for as long as the menu is growing, and until the reader or ↑↓ scroll it,
/// the list is put back at its top.
///
/// Under that scale AppKit also snaps the clip view to device pixels, so the list cannot sit at
/// exactly 0 until the menu stops growing: putting it back lands it a fraction of a point off,
/// which reports a new offset. Put back from inside that report, the two chased each other within
/// one display pass, and with the pointer over the window AppKit's cursor hit-testing kept the
/// chase going until it threw. So only a drift of a point or more counts, and the list is put
/// back once, on the main queue's next turn, however many offsets one pass reports.
struct SHMenuListStartsAtTop: ViewModifier {
    /// The list's first row. (Not a zero-height marker: a lazy stack that starts with one
    /// misplaces every row a scroll aims at.)
    let top: String?
    let proxy: ScrollViewProxy
    let list: SHMenuListMotion

    /// Past the overlay motion's settle (about 1.7× its 180ms anchor), with room to spare.
    private static let growing = Duration.seconds(SH.Motion.overlay.duration * 3)
    /// Less than this is the growth's pixel snapping, not a drift.
    private static let drift: CGFloat = 1

    func body(content: Content) -> some View {
        content
            .onScrollPhaseChange { _, phase in if phase != .idle { list.moved = true } }
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, offset in
                guard let top, !list.moved, !list.returning, abs(offset) >= Self.drift,
                      ContinuousClock.now - list.appeared < Self.growing else { return }
                list.returning = true
                Task { @MainActor in
                    list.returning = false
                    guard !list.moved else { return }
                    #if DEBUG
                    SHMenuDiagnostics.listReturns += 1
                    #endif
                    proxy.scrollTo(top, anchor: .top)
                }
            }
    }
}

/// When a menu's list appeared, whether it has been scrolled since, and whether it is about to be
/// put back at its top: bookkeeping, read and written as the list moves (never while drawing), so
/// a plain reference.
final class SHMenuListMotion {
    let appeared = ContinuousClock.now
    var moved = false
    var returning = false
}

// MARK: Slash menu

/// A command the slash menu offers: pi's registry, never hard-coded.
public struct SHSlashCommand: Identifiable, Equatable, Sendable {
    public var id: String { name }
    public var name: String
    public var description: String?
    /// "[session]" after the name, in `textTertiary`.
    public var arguments: String?
    /// "prompt" for a prompt template, shown as a tag.
    public var tag: String?
    /// An argument row's command before it, in `textSecondary` ("/login" before "anthropic"): the
    /// name then shows without its slash.
    public var lead: String?
    /// A word trailing the row in caption, in its tone ("Not signed in", "Signed in").
    public var status: Status?

    public struct Status: Equatable, Sendable {
        public enum Tone: Sendable { case tertiary, secondary, attention, done }
        public var text: String
        public var tone: Tone
        public init(_ text: String, tone: Tone) {
            self.text = text
            self.tone = tone
        }
    }

    public init(name: String, description: String? = nil, arguments: String? = nil, tag: String? = nil, lead: String? = nil,
                status: Status? = nil) {
        self.name = name
        self.description = description
        self.arguments = arguments
        self.tag = tag
        self.lead = lead
        self.status = status
    }

    /// What its row is labelled.
    public var spokenLabel: String {
        (lead.map { $0 + " " + name } ?? "/\(name)") + (description.map { ", \($0)" } ?? "")
            + (status.map { ", \($0.text)" } ?? "")
    }
}

/// The slash menu (SlashMenu board): as wide as the composer card, "Commands · n of m", then
/// one-line 36pt rows: the command in mono 12.5 with the typed prefix in semibold `textPrimary`,
/// the rest `textSecondary` and its argument hint `textTertiary` (a column at least 150pt wide,
/// never wrapping), its description truncating at the end, a tag for prompt templates and
/// skills, and ⏎ on the highlighted row. At most 8 rows show, fewer when `maxHeight` leaves less
/// room. The field keeps focus and drives the selection.
///
/// Rows are lazy and redraw only when their command, its typed prefix, or their highlight
/// changes. ↑↓ scroll the highlight into view; the pointer's highlight is already under the
/// pointer, so a hover (or the list scrolling under a still pointer) never scrolls it.
public struct SHSlashMenu: View {
    let commands: [SHSlashCommand]
    let total: Int
    let query: String
    let title: String
    @Binding var selection: Int
    let maxHeight: CGFloat?
    let onChoose: (SHSlashCommand) -> Void
    /// The row the pointer just highlighted, until the highlight's change is seen.
    @State private var pointed: Int?
    @State private var listMotion = SHMenuListMotion()

    /// `title` heads it: "Commands", or an argument list's ("Sign in to · opens Settings").
    public init(commands: [SHSlashCommand], total: Int, query: String, title: String = "Commands", selection: Binding<Int>,
                maxHeight: CGFloat? = nil, onChoose: @escaping (SHSlashCommand) -> Void) {
        self.commands = commands
        self.total = total
        self.query = query
        self.title = title
        _selection = selection
        self.maxHeight = maxHeight
        self.onChoose = onChoose
    }

    public var body: some View {
        let rows = CGFloat(min(max(commands.count, 1), Self.visibleRows(in: maxHeight)))
        VStack(alignment: .leading, spacing: 0) {
            SHMenuHeader(title, trailing: "\(commands.count) of \(total)")
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(commands.enumerated()), id: \.element.name) { index, command in
                            SHSlashRow(command: command, typed: typed(command), index: index, highlighted: index == selection, choose: onChoose,
                                       hover: { index in
                                           guard index != selection else { return }
                                           pointed = index
                                           selection = index
                                       })
                                .equatable()
                        }
                        if commands.isEmpty {
                            Text(Self.emptyText(query: query)).font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
                                .padding(.horizontal, SH.Space.l)
                                .frame(height: SHComposerMetrics.slashRowHeight)
                        }
                    }
                }
                .modifier(SHMenuListStartsAtTop(top: commands.first?.name, proxy: proxy, list: listMotion))
                .frame(height: rows * SHComposerMetrics.slashRowHeight)
                .onChange(of: selection) { _, index in
                    // Each pointer move is seen once, so a later ↑↓ back to that row still shows it.
                    defer { pointed = nil }
                    guard index != pointed, commands.indices.contains(index) else { return }
                    listMotion.moved = true
                    proxy.scrollTo(commands[index].name)
                }
            }
        }
        .modifier(SHMenuSurface(width: nil))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }

    public nonisolated static func emptyText(query: String) -> String { "No command matches “/\(query)”" }

    /// How many rows fit a menu at most `height` tall (at least one, at most the board's eight).
    static func visibleRows(in height: CGFloat?) -> Int {
        guard let height, height.isFinite else { return SHComposerMetrics.menuMaxRows }
        let room = height - SHComposerMetrics.menuHeaderHeight - 2 * SH.Space.s
        return max(1, min(SHComposerMetrics.menuMaxRows, Int((room / SHComposerMetrics.slashRowHeight).rounded(.down))))
    }

    /// How much of the command's name the query types: its whole length when it is a prefix.
    private func typed(_ command: SHSlashCommand) -> Int {
        command.name.lowercased().hasPrefix(query.lowercased()) ? query.count : 0
    }
}

/// One command in the slash menu. Equatable on what it draws (closures aside), so a highlight
/// moving redraws the two rows it moves between.
struct SHSlashRow: View, Equatable {
    let command: SHSlashCommand
    /// The length of the typed prefix, in semibold.
    let typed: Int
    let index: Int
    let highlighted: Bool
    let choose: (SHSlashCommand) -> Void
    let hover: (Int) -> Void

    static func == (a: Self, b: Self) -> Bool {
        a.command == b.command && a.typed == b.typed && a.index == b.index && a.highlighted == b.highlighted
    }

    var body: some View {
        let sh = Color.sh
        SHMenuRow(highlighted: highlighted, spacing: Self.spacing, padding: Self.padding,
                  height: SHComposerMetrics.slashRowHeight, action: { choose(command) }, onHover: { hover(index) }) {
            // The whole command on one line: the description gives way first.
            name
                .lineLimit(1)
                .frame(minWidth: SHComposerMetrics.slashNameWidth, alignment: .leading)
                .layoutPriority(1)
            Text(command.description ?? "").font(.shSans(13)).foregroundStyle(sh.textSecondary)
                .lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            #if os(macOS)
            // The board writes the kind as a word: "Prompt".
            if let tag = command.tag { Text(tag.prefix(1).uppercased() + tag.dropFirst()).font(.sh(.caption)).foregroundStyle(sh.textTertiary).fixedSize() }
            #else
            if let tag = command.tag { SHTag(tag) }
            #endif
            if let status = command.status {
                Text(status.text).font(.sh(.caption)).foregroundStyle(Self.color(status.tone)).lineLimit(1).fixedSize()
            }
            if highlighted {
                #if os(macOS)
                Text("↵").font(.sh(.caption)).foregroundStyle(sh.textTertiary).accessibilityHidden(true)
                #else
                Text("⏎").font(.shMono(11)).foregroundStyle(sh.running).accessibilityHidden(true)
                #endif
            }
        }
        .help(command.lead.map { $0 + " " + command.name } ?? "/" + command.name + (command.arguments.map { " " + $0 } ?? ""))
        .accessibilityLabel(command.spokenLabel)
    }

    /// The boards' `.mi`: 10pt between parts and 8pt at the sides; touch and the old menu keep 12.
    private static var spacing: CGFloat {
        #if os(macOS)
        10
        #else
        SH.Space.l
        #endif
    }
    private static var padding: EdgeInsets {
        #if os(macOS)
        EdgeInsets(top: 0, leading: SH.Space.m, bottom: 0, trailing: SH.Space.m)
        #else
        EdgeInsets(top: 0, leading: SH.Space.l, bottom: 0, trailing: SH.Space.l)
        #endif
    }

    static func color(_ tone: SHSlashCommand.Status.Tone) -> Color {
        switch tone {
        case .tertiary: .sh.textTertiary
        case .secondary: .sh.textSecondary
        case .attention: .sh.lanternText
        case .done: .sh.done
        }
    }

    private var name: Text {
        let sh = Color.sh
        if let lead = command.lead {
            // An argument row: "/login" quiet, then the argument with what's typed in semibold.
            let head = Text(lead + " ").foregroundStyle(sh.textTertiary)
            let typedPart = Text(String(command.name.prefix(typed))).fontWeight(.semibold).foregroundStyle(sh.textPrimary)
            let rest = Text(String(command.name.dropFirst(typed))).foregroundStyle(sh.textPrimary)
            return Text("\(head)\(typedPart)\(rest)").font(.shMono(12.5))
        }
        let head = Text("/" + command.name.prefix(typed)).fontWeight(.semibold).foregroundStyle(sh.textPrimary)
        let tail = Text(String(command.name.dropFirst(typed))).foregroundStyle(sh.textSecondary)
        let arguments = Text(command.arguments.map { " " + $0 } ?? "").foregroundStyle(sh.textTertiary)
        return Text("\(head)\(tail)\(arguments)").font(.shMono(12.5))
    }
}

// MARK: Model picker

/// A model the picker offers.
public struct SHModelOption: Identifiable, Equatable, Sendable {
    public var id: String
    /// The name the row shows ("claude-opus"), truncated in the middle when long.
    public var title: String
    /// The row's second line, truncated at its end: the model's thinking levels ("Off, Low,
    /// Medium, High", "No thinking").
    public var subtitle: String?
    /// A trailing note in mono 11 (the context size, "200K").
    public var note: String?
    public var isCurrent: Bool
    /// The model offers a raised service tier (Fast).
    public var fast: Bool
    /// The thinking level in use ("Medium") when this is the current model.
    public var currentLevel: String?

    public init(id: String, title: String, subtitle: String? = nil, note: String? = nil, isCurrent: Bool = false, fast: Bool = false,
                currentLevel: String? = nil) {
        self.currentLevel = currentLevel
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.note = note
        self.isCurrent = isCurrent
        self.fast = fast
    }
}

public struct SHModelSection: Identifiable, Equatable, Sendable {
    public var id: String { title }
    public var title: String
    public var options: [SHModelOption]

    public init(title: String, options: [SHModelOption]) {
        self.title = title
        self.options = options
    }
}

/// The model picker's list, flattened once from its sections: one row per section header and per model, and each model's
/// position among the models.
public struct SHModelList: Equatable, Sendable {
    public struct Row: Identifiable, Equatable, Sendable {
        public enum Kind: Equatable, Sendable {
            case header(String)
            case option(SHModelOption, position: Int)
        }

        /// Unique in the list: a model can be in Recent and in its provider's section.
        public let id: String
        public let kind: Kind
    }

    public let rows: [Row]
    /// Every model in order.
    public let options: [SHModelOption]

    public init(sections: [SHModelSection]) {
        var rows: [Row] = []
        var options: [SHModelOption] = []
        for section in sections where !section.options.isEmpty {
            rows.append(Row(id: "#" + section.title, kind: .header(section.title)))
            for option in section.options {
                rows.append(Row(id: section.title + "/" + option.id, kind: .option(option, position: options.count)))
                options.append(option)
            }
        }
        self.rows = rows
        self.options = options
    }
}

// MARK: Model settings choices

/// A thinking level the model controls offer ("Low", note "quick").
public struct SHThinkingOption: Identifiable, Equatable, Sendable {
    public var id: String
    public var title: String
    /// What the level means ("quick"), a tooltip on its meter mark.
    public var note: String?

    public init(id: String, title: String, note: String? = nil) {
        self.id = id
        self.title = title
        self.note = note
    }
}

/// A speed the model controls offer ("Fast", "Faster responses, billed at a higher rate").
public struct SHSpeedOption: Identifiable, Equatable, Sendable {
    public var id: String
    public var title: String
    /// What the tier does, used for help and accessibility.
    public var detail: String
    /// The raised tier is the on position of the Fast switch.
    public var boosted: Bool

    public init(id: String, title: String, detail: String, boosted: Bool = false) {
        self.id = id
        self.title = title
        self.detail = detail
        self.boosted = boosted
    }
}
