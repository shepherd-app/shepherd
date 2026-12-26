import SwiftUI

// The composer's touch parts (MobileThread, MobileQueue, iPadThread, DuoClosedThread boards): the
// one-line pill with its action inside, on every touch screen, and the slash-command list that
// opens above the composer while a draft is "/…".

public enum SHTouchComposerMetrics {
    /// The pill's minimum height (the boards' `.gt-cmp`: 52, a full-radius capsule).
    public static let capsuleHeight: CGFloat = 52
    /// The attach button's circle at the pill's leading end.
    public static let attachSize: CGFloat = 42
    /// The + glyph in it.
    public static let plusGlyph: CGFloat = 22
    /// The action's circle inside the pill (`SHComposerMetrics.actionSize`).
    public static let actionSize: CGFloat = SHComposerMetrics.actionSize
    /// The pill's padding: 4 before the attach button, 6 after the action; 6 between its parts.
    public static let leadingPadding: CGFloat = SH.Space.xs
    public static let trailingPadding: CGFloat = SH.Space.s
    public static let gap: CGFloat = SH.Space.s
    /// The two-row card a narrow column draws (DuoComposerA): the words over a 48pt row of buttons, on the touch bubble's radius,
    /// 8 after the action.
    public static let stackedRowHeight: CGFloat = 48
    public static let stackedFieldTop: CGFloat = 14
    public static let stackedRadius: CGFloat = SH.Radius.touchBubble
    public static let stackedTrailingPadding: CGFloat = SH.Space.m
    /// The model chip's text (the boards' 13).
    public static let chipSize: CGFloat = 13
    /// Use, beside a suggested prompt (SuggestBPhone): its pill.
    public static let useHeight: CGFloat = 30
    public static let usePadding: CGFloat = 13
    /// A command row's minimum height.
    public static let commandRowHeight: CGFloat = SH.Height.touch
    /// Command rows the list shows before it scrolls.
    public static let commandRows = 5
    /// The command name's column on a wide composer (iPad); a phone stacks name over description.
    public static let commandNameWidth: CGFloat = 190
    public static let commandNameSize: CGFloat = 14
    public static let commandRuleInset: CGFloat = SH.Space.xl
    /// The menu's header (iPadPortrait's `.gt-qh`).
    public static let commandHeaderHeight: CGFloat = 42
}

/// The touch composer's + (the boards' `.gt-att`): a light plus in `textSecondary`, centred in a `side`-point square. A thread's
/// composer and New thread draw this one label, each inside its own menu or photo picker.
public struct SHTouchAttachLabel: View {
    let side: CGFloat

    /// Nonisolated: a photo picker builds its label off the main actor.
    nonisolated public init(side: CGFloat = SHTouchComposerMetrics.attachSize) {
        self.side = side
    }

    public var body: some View {
        Image(systemName: "plus")
            .font(.system(size: SHTouchComposerMetrics.plusGlyph, weight: .light))
            .foregroundStyle(Color.sh.textSecondary)
            .frame(width: side, height: side)
            .contentShape(Rectangle())
    }
}

/// The touch composer's model chip (the boards' `.md`): the harness's mark before the model where one is named
/// (`SHComposerHarnessMark`), the model, its thinking level dimmed after it, and the chevron where it can change, in 13pt
/// `textSecondary`. A thread's composer and New thread draw this one label inside their own buttons.
public struct SHTouchModelChipLabel: View {
    let model: String
    /// The harness's id ("pi", "kestrel"), whose mark leads the chip.
    let harness: String?
    let thinking: String?
    let changeable: Bool
    /// The model can't run now (HarnessReadyTouch): a warning takes the mark's place.
    let warning: Bool
    let padding: CGFloat
    let minHeight: CGFloat

    public init(model: String, harness: String? = nil, thinking: String? = nil, changeable: Bool = true, warning: Bool = false,
                padding: CGFloat = SH.Space.xs, minHeight: CGFloat = SHTouchComposerMetrics.attachSize) {
        self.model = model
        self.harness = harness
        self.thinking = thinking
        self.changeable = changeable
        self.warning = warning
        self.padding = padding
        self.minHeight = minHeight
    }

    public var body: some View {
        HStack(spacing: SH.Space.xs) {
            if warning { SHChipWarning() } else if let harness { SHComposerHarnessMark(id: harness) }
            Text(model).lineLimit(1).truncationMode(.middle)
            if let thinking { Text(thinking).foregroundStyle(Color.sh.textTertiary).lineLimit(1) }
            if changeable { SHChipChevron() }
        }
        .font(.shSans(SHTouchComposerMetrics.chipSize))
        .foregroundStyle(Color.sh.textSecondary)
        .padding(.horizontal, padding)
        .frame(minHeight: minHeight)
        .contentShape(Rectangle())
    }
}

/// The thread's field on every touch screen (MobileThread, MobileQueue, iPadThread, DuoClosedThread boards): one pill, the
/// attach button at its leading edge, the words growing to a few lines, the model chip, then the
/// context ring and action (Send or Stop). A flat `bgRaised` capsule on the `lift` shadow with a
/// hairline, never live glass. Everything else the composer offers (commands, thinking level, speed)
/// opens from the attach button and the model chip.
///
/// `stacked(true)` (a narrow column: iPhone Duo's front screen, a phone with dictation; DuoComposerA) gives the words the card's
/// whole width and puts the buttons in a row under them: the leading ones at the left, the trailing ones and the action at the
/// right, so the model's name never has to give way to the words.
public struct SHCapsuleComposer<Leading: View, Field: View, Trailing: View, Action: View>: View {
    let leading: Leading?
    let field: Field
    let trailing: Trailing
    let action: Action
    private var stacked = false
    @Environment(\.dynamicTypeSize) private var typeSize

    /// Draws the words over a row of buttons (DuoComposerA) rather than one row.
    public func stacked(_ stacked: Bool) -> Self {
        var composer = self
        composer.stacked = stacked
        return composer
    }

    public init(@ViewBuilder leading: () -> Leading, @ViewBuilder field: () -> Field, @ViewBuilder trailing: () -> Trailing,
                @ViewBuilder action: () -> Action) {
        self.leading = leading()
        self.field = field()
        self.trailing = trailing()
        self.action = action()
    }

    public var body: some View {
        let M = SHTouchComposerMetrics.self
        let radius = stacked && !typeSize.isAccessibilitySize ? M.stackedRadius : M.capsuleHeight / 2
        let shape = RoundedRectangle(cornerRadius: radius)
        Group {
            if typeSize.isAccessibilitySize {
                // From the accessibility sizes the words take the pill's whole width and the buttons sit in a row under them: beside
                // the model's name the field was a few letters wide.
                VStack(alignment: .leading, spacing: 0) {
                    field
                        .padding(.vertical, SH.Space.m)
                        .padding(.horizontal, SH.Space.xl - M.leadingPadding)
                        .frame(maxWidth: .infinity, minHeight: M.capsuleHeight, alignment: .leading)
                    HStack(alignment: .center, spacing: M.gap) {
                        if let leading {
                            leading.frame(minWidth: M.attachSize, minHeight: M.capsuleHeight)
                        }
                        Spacer(minLength: 0)
                        trailing
                            .frame(minHeight: M.capsuleHeight)
                            .layoutPriority(1)
                        action
                            .frame(minHeight: M.capsuleHeight)
                    }
                }
            } else if stacked {
                SHStackedComposerLayout {
                    field
                        .padding(.top, M.stackedFieldTop)
                        .padding(.bottom, SH.Space.xxs)
                        .padding(.horizontal, SH.Space.xl - M.leadingPadding)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(alignment: .center, spacing: 0) {
                        if let leading {
                            leading.frame(minWidth: M.attachSize)
                        }
                        Spacer(minLength: 0)
                        trailing.layoutPriority(1)
                        action
                    }
                    .frame(height: M.stackedRowHeight)
                    .padding(.trailing, M.stackedTrailingPadding - M.trailingPadding)
                }
            } else {
                HStack(alignment: .bottom, spacing: M.gap) {
                    if let leading {
                        leading.frame(minWidth: M.attachSize, minHeight: M.capsuleHeight)
                    }
                    field
                        .padding(.vertical, (M.capsuleHeight - SHTextStyle.body.size * SHTextStyle.body.lineHeight) / 2)
                        .padding(.leading, leading == nil ? SH.Space.xl - M.leadingPadding : 0)
                        .frame(minHeight: M.capsuleHeight, alignment: .leading)
                    // The model's name is read whole; the words give way to it.
                    trailing
                        .frame(minHeight: M.capsuleHeight)
                        .layoutPriority(1)
                    action
                        .frame(minHeight: M.capsuleHeight)
                }
            }
        }
        .padding(.leading, M.leadingPadding)
        .padding(.trailing, M.trailingPadding)
        .background(Color.sh.bgRaised, in: shape)
        .shBorder(Color.sh.lineSubtle, radius: radius)
        .shLift(shape)
    }
}

/// The stacked card's words over its row of buttons, as a VStack draws them, except that the words aren't laid out for a width no
/// wider than the row's narrowest. An ancestor stack asks how narrow the card can be, then asks and places it at that width; a
/// VStack would lay the whole draft out there too, a second layout per keystroke at a width the card is never seen at.
struct SHStackedComposerLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 2 else { return .zero }
        let row = subviews[1].sizeThatFits(proposal)
        let field = subviews[0].sizeThatFits(ProposedViewSize(width: fieldWidth(proposal.width, subviews), height: nil))
        return CGSize(width: max(row.width, field.width), height: row.height + field.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else { return }
        let field = subviews[0].sizeThatFits(ProposedViewSize(width: fieldWidth(bounds.width, subviews), height: nil)).height
        subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(width: fieldWidth(bounds.width, subviews), height: field))
        subviews[1].place(at: CGPoint(x: bounds.minX, y: bounds.minY + field),
                          proposal: ProposedViewSize(width: bounds.width, height: bounds.height - field))
    }

    /// The width the words are laid out at: none where the row of buttons needs all of it.
    private func fieldWidth(_ width: CGFloat?, _ subviews: Subviews) -> CGFloat? {
        (width ?? .infinity) <= subviews[1].sizeThatFits(ProposedViewSize(width: 0, height: nil)).width ? 0 : width
    }
}

extension SHCapsuleComposer where Trailing == EmptyView {
    public init(@ViewBuilder leading: () -> Leading, @ViewBuilder field: () -> Field, @ViewBuilder action: () -> Action) {
        self.init(leading: leading, field: field, trailing: { EmptyView() }, action: action)
    }
}

extension SHCapsuleComposer where Leading == EmptyView, Trailing == EmptyView {
    /// A capsule with no attach button (the host takes no images and offers no commands).
    public init(@ViewBuilder field: () -> Field, @ViewBuilder action: () -> Action) {
        self.leading = nil
        self.field = field()
        self.trailing = EmptyView()
        self.action = action()
    }
}

extension SHCapsuleComposer where Leading == EmptyView {
    public init(@ViewBuilder field: () -> Field, @ViewBuilder trailing: () -> Trailing, @ViewBuilder action: () -> Action) {
        self.leading = nil
        self.field = field()
        self.trailing = trailing()
        self.action = action()
    }
}

/// A suggested prompt in the empty field (SuggestBPhone, SuggestBPad boards): the words in the placeholder's color, then Use, which
/// puts them in the field. A tap on the words is the field's own. The pill is taller than the line it sits on and takes no room
/// from it, so the composer keeps the height the first typed word gives it.
public struct SHTouchSuggestion: View {
    let words: String
    let fills: Bool
    let use: () -> Void

    public init(_ words: String, fills: Bool, use: @escaping () -> Void) {
        self.words = words
        self.fills = fills
        self.use = use
    }

    public var body: some View {
        let M = SHTouchComposerMetrics.self
        HStack(spacing: SH.Space.m) {
            Text(words)
                .font(.sh(.body))
                .foregroundStyle(Color.sh.textTertiary)
                .lineLimit(1)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            if fills { Spacer(minLength: 0) }
            Button(action: use) {
                Text("Use")
                    .font(.shSans(M.chipSize, .medium))
                    .foregroundStyle(Color.sh.textPrimary)
                    .padding(.horizontal, M.usePadding)
                    .frame(height: M.useHeight)
                    .background(Color.sh.bgSelected, in: Capsule())
                    .frame(height: SH.Height.touch)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .padding(.vertical, (SHTextStyle.body.size * SHTextStyle.body.lineHeight - SH.Height.touch) / 2)
            .accessibilityLabel("Use suggestion: \(words)")
        }
    }
}

/// A slash command as the touch list draws it.
public struct SHTouchCommand: Identifiable, Equatable, Sendable {
    public var id: String { name }
    public var name: String
    public var description: String?
    /// A prompt template's argument hint ("[session]"), drawn after the name.
    public var arguments: String?
    /// "prompt" or "skill"; none for an extension command.
    public var tag: String?

    public init(name: String, description: String? = nil, arguments: String? = nil, tag: String? = nil) {
        self.name = name
        self.description = description
        self.arguments = arguments
        self.tag = tag
    }
}

/// The commands a "/…" draft matches (iPadPortrait board): "Commands" over the count of matches (or "n of m" before anything is typed),
/// then one 44pt row per command, the typed prefix in semibold. A phone stacks each name over its
/// description; a wide composer puts them side by side. Past `commandRows` rows it scrolls.
public struct SHTouchCommandList: View {
    let commands: [SHTouchCommand]
    let total: Int
    let query: String
    let title: String
    let wide: Bool
    let onChoose: (SHTouchCommand) -> Void

    public init(commands: [SHTouchCommand], total: Int, query: String, title: String = "Commands", wide: Bool,
                onChoose: @escaping (SHTouchCommand) -> Void) {
        self.title = title
        self.commands = commands
        self.total = total
        self.query = query
        self.wide = wide
        self.onChoose = onChoose
    }

    public var body: some View {
        let sh = Color.sh
        let shape = RoundedRectangle(cornerRadius: SHSidebarMetrics.touchPanelRadius)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: SH.Space.m) {
                Text(title).font(.sh(.ui, weight: .medium)).foregroundStyle(sh.textSecondary)
                Text(query.isEmpty ? "\(commands.count) of \(total)" : "\(commands.count) match “/\(query)”")
                    .font(.sh(.ui)).foregroundStyle(sh.textTertiary).monospacedDigit()
                Spacer(minLength: SH.Space.m)
            }
            .padding(.leading, SH.Space.xl)
            .padding(.trailing, SH.Space.s)
            .frame(height: SHTouchComposerMetrics.commandHeaderHeight)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            if commands.isEmpty {
                Text("No command matches").font(.sh(.ui, weight: .regular)).foregroundStyle(sh.textTertiary)
                    .padding(.horizontal, SH.Space.xl)
                    .frame(minHeight: SHTouchComposerMetrics.commandRowHeight)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(commands) { command in
                            // The board's hairline between rows, from the name's column to the edge.
                            if command.id != commands.first?.id { SHHairline().padding(.leading, SHTouchComposerMetrics.commandRuleInset) }
                            Button { onChoose(command) } label: { row(command) }
                                .buttonStyle(.shRow(radius: 0))
                                .accessibilityLabel("/\(command.name)" + (command.arguments.map { " \($0)" } ?? "")
                                                    + (command.description.map { ", \($0)" } ?? ""))
                        }
                    }
                    .padding(.bottom, SH.Space.s)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: CGFloat(SHTouchComposerMetrics.commandRows) * SHTouchComposerMetrics.commandRowHeight + SH.Space.s)
                .fixedSize(horizontal: false, vertical: commands.count <= SHTouchComposerMetrics.commandRows)
            }
        }
        .background(sh.bgRaised, in: shape)
        .clipShape(shape)
        .shBorder(sh.lineStrong, radius: SHSidebarMetrics.touchPanelRadius)
    }

    @ViewBuilder private func row(_ command: SHTouchCommand) -> some View {
        let sh = Color.sh
        // Only a name that starts with the query shows it typed; one that merely contains it is plain.
        let prefix = command.name.lowercased().hasPrefix(query.lowercased()) ? query.count : 0
        let typed = Text(String(command.name.prefix(prefix))).fontWeight(.semibold).foregroundStyle(sh.textPrimary)
        let rest = Text(String(command.name.dropFirst(prefix))).foregroundStyle(sh.textPrimary)
        let arguments = Text(command.arguments.map { " " + $0 } ?? "").foregroundStyle(sh.textTertiary)
        let name = Text("\(Text("/").foregroundStyle(sh.textPrimary))\(typed)\(rest)\(arguments)")
        let layout = wide
            ? AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: SH.Space.l))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: SH.Space.xxs))
        HStack(spacing: SH.Space.m) {
            layout {
                name.font(.shMono(SHTouchComposerMetrics.commandNameSize)).lineLimit(1)
                    .frame(width: wide ? SHTouchComposerMetrics.commandNameWidth : nil, alignment: .leading)
                if let description = command.description {
                    Text(description).font(wide ? .shSans(SHTouchComposerMetrics.commandNameSize) : .sh(.caption, weight: .regular)).foregroundStyle(sh.textSecondary)
                        .lineLimit(wide ? 1 : 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let tag = command.tag {
                // A word at the row's end, as the board has it.
                Text(tag).font(.sh(.ui)).foregroundStyle(sh.textTertiary)
            }
        }
        .padding(.horizontal, SH.Space.xl)
        .padding(.vertical, SH.Space.s)
        .frame(minHeight: SHTouchComposerMetrics.commandRowHeight)
        .contentShape(Rectangle())
    }
}
