import SwiftUI

// The iPhone, iPad and iPhone Duo boards' controls (`gt-btn`, `gt-pri`, `gt-seg`, `gt-sw`), one of each. They do the jobs of the
// Mac's `SHButtonStyle`, `SHSegmentedPicker` and `SHSwitch` at a finger's size.

/// Their sizes. A control drawn under 44pt answers a touch across 44 (`shTouchOverhang`), without growing its row.
public enum SHTouchControlMetrics {
    /// A pill button: 36pt, its text 14pt, 14pt in.
    public static let pillHeight: CGFloat = 36
    public static let pillPadding: CGFloat = 14
    public static let pillText: CGFloat = 14
    /// A page's or sheet's one action, and the same sized to its words (iPad's popovers and bars).
    public static let primaryHeight: CGFloat = 50
    public static let compactPrimaryHeight: CGFloat = 40
    /// The segmented capsule, its segments 3pt inside it at 13pt.
    public static let segmentsHeight: CGFloat = 36
    public static let segmentsInset: CGFloat = 3
    public static let segmentText: CGFloat = 13
    /// The switch: 52×32 with a 28pt knob.
    public static let switchWidth: CGFloat = 52
    public static let switchHeight: CGFloat = 32
    public static let switchInset: CGFloat = SH.Space.xxs
}

extension View {
    /// A 44pt-tall target for a control drawn `height` points tall, reaching past its edges, so nothing around it moves.
    func shTouchOverhang(height: CGFloat) -> some View {
        contentShape(Rectangle().inset(by: -max(0, (SH.Height.touch - height) / 2)))
    }
}

/// A pill button (`gt-btn`): 36pt, 14 medium. `.primary` is the ink fill, `.secondary` the selected fill, `.edge` a hairline only.
public struct SHTouchPillStyle: ButtonStyle {
    public enum Kind: Sendable { case primary, secondary, edge }

    let kind: Kind

    public init(_ kind: Kind = .secondary) { self.kind = kind }

    public func makeBody(configuration: Configuration) -> some View {
        SHTouchPill(configuration: configuration, kind: kind)
    }
}

extension ButtonStyle where Self == SHTouchPillStyle {
    public static var shTouchPill: SHTouchPillStyle { SHTouchPillStyle() }
    public static func shTouchPill(_ kind: SHTouchPillStyle.Kind) -> SHTouchPillStyle { SHTouchPillStyle(kind) }
}

private struct SHTouchPill: View {
    let configuration: ButtonStyleConfiguration
    let kind: SHTouchPillStyle.Kind
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        let sh = Color.sh
        let M = SHTouchControlMetrics.self
        let primary = kind == .primary
        configuration.label
            .font(.shSans(M.pillText, .medium))
            .lineLimit(1)
            .foregroundStyle(primary ? (enabled ? sh.textOnPrimary : sh.textTertiary) : sh.textPrimary)
            .padding(.horizontal, M.pillPadding)
            .frame(minHeight: M.pillHeight)
            .background(primary && enabled ? sh.primary : kind == .edge ? .clear : sh.bgSelected, in: Capsule())
            .overlay { Capsule().strokeBorder(kind == .edge ? sh.lineSubtle : .clear) }
            .opacity(configuration.isPressed ? 0.8 : 1)
            // An unavailable ink pill has its own colors; the others fade.
            .shEnabledOpacity(enabled || primary)
            .shTouchOverhang(height: M.pillHeight)
    }
}

/// A page's or sheet's one action (`gt-pri`): a 50pt ink capsule across the width, 15 semibold. Unavailable it goes to the selected
/// fill with tertiary words, not faded. `compact` sizes it to its words, 40pt tall.
public struct SHTouchPrimaryStyle: ButtonStyle {
    let compact: Bool

    public init(compact: Bool = false) { self.compact = compact }

    public func makeBody(configuration: Configuration) -> some View {
        SHTouchPrimary(configuration: configuration, compact: compact)
    }
}

extension ButtonStyle where Self == SHTouchPrimaryStyle {
    public static var shTouchPrimary: SHTouchPrimaryStyle { SHTouchPrimaryStyle() }
    public static var shTouchPrimaryCompact: SHTouchPrimaryStyle { SHTouchPrimaryStyle(compact: true) }
}

private struct SHTouchPrimary: View {
    let configuration: ButtonStyleConfiguration
    let compact: Bool
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        let sh = Color.sh
        let height = compact ? SHTouchControlMetrics.compactPrimaryHeight : SHTouchControlMetrics.primaryHeight
        configuration.label
            .font(.sh(.ui, weight: .semibold))
            .foregroundStyle(enabled ? sh.textOnPrimary : sh.textTertiary)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, compact ? SH.Space.xl + SH.Space.xs : 0)
            .frame(maxWidth: compact ? nil : .infinity, minHeight: height)
            .background(enabled ? (configuration.isPressed ? sh.primaryPressed : sh.primary) : sh.bgSelected, in: Capsule())
            .shTouchOverhang(height: height)
    }
}

/// A few choices in one capsule (`gt-seg`): 36pt on the selected fill, the chosen one a raised pill on the lift. An option's `note`
/// ("5", "1 failed") follows its title in tertiary; one that `failed` has a red dot in the note's place, and the note stays spoken.
public struct SHTouchSegments<Value: Hashable>: View {
    public struct Option: Identifiable {
        let value: Value
        let title: String
        let note: String?
        let failed: Bool
        public var id: Value { value }

        public init(value: Value, title: String, note: String? = nil, failed: Bool = false) {
            self.value = value
            self.title = title
            self.note = note
            self.failed = failed
        }
    }

    let label: String
    @Binding var selection: Value
    let options: [Option]

    /// `label` names the choice to VoiceOver.
    public init(_ label: String, selection: Binding<Value>, options: [Option]) {
        self.label = label
        _selection = selection
        self.options = options
    }

    public init(_ label: String, selection: Binding<Value>, options: [(Value, String)]) {
        self.init(label, selection: selection, options: options.map { Option(value: $0.0, title: $0.1) })
    }

    public var body: some View {
        let sh = Color.sh
        let M = SHTouchControlMetrics.self
        let height = M.segmentsHeight - 2 * M.segmentsInset
        HStack(spacing: SH.Space.xxs) {
            ForEach(options) { option in
                let selected = option.value == selection
                Button { selection = option.value } label: {
                    HStack(spacing: SH.Space.xs) {
                        Text(option.title)
                            .font(.shSans(M.segmentText, .medium))
                            .foregroundStyle(selected ? sh.textPrimary : sh.textSecondary)
                        if option.failed {
                            SHStatusDot(.failed)
                        } else if let note = option.note {
                            Text(note).font(.shSans(M.segmentText)).foregroundStyle(sh.textTertiary)
                        }
                    }
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .padding(.horizontal, SH.Space.xs)
                    .frame(maxWidth: .infinity, minHeight: height)
                    .background {
                        Capsule().fill(sh.bgRaised)
                            .shadow(color: sh.liftNear, radius: 1, y: 1)
                            .opacity(selected ? 1 : 0)
                    }
                    .shTouchOverhang(height: height)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(option.note.map { "\(option.title), \($0)" } ?? option.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(M.segmentsInset)
        .background(sh.bgSelected, in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }
}

/// The switch (`gt-sw`): 52×32, ink while on, on a native `Toggle`, so VoiceOver and the keyboard see a real toggle.
public struct SHTouchSwitchStyle: ToggleStyle {
    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        SHTouchSwitch(configuration: configuration)
    }
}

extension ToggleStyle where Self == SHTouchSwitchStyle {
    public static var shTouchSwitch: SHTouchSwitchStyle { SHTouchSwitchStyle() }
}

private struct SHTouchSwitch: View {
    let configuration: ToggleStyleConfiguration
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        let sh = Color.sh
        let on = configuration.isOn
        Button { configuration.isOn.toggle() } label: {
            Capsule()
                .fill(on ? sh.primary : sh.bgSelected)
                .frame(width: SHTouchControlMetrics.switchWidth, height: SHTouchControlMetrics.switchHeight)
                .overlay(alignment: on ? .trailing : .leading) {
                    Circle()
                        .fill(on ? sh.knobOn : sh.knobOff)
                        .shadow(color: sh.knobShadow, radius: SH.Space.xxs, y: SH.Space.xxs / 2)
                        .padding(SHTouchControlMetrics.switchInset)
                }
                .frame(minHeight: SH.Height.touch)
                .contentShape(Rectangle())
                .shComponentAnimation(.content, value: on)
        }
        .buttonStyle(.plain)
        .shEnabledOpacity(enabled)
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }
        }
    }
}

#Preview("Touch controls") {
    @Previewable @State var kind = "Run"
    @Previewable @State var on = true
    SHPreviewBoth {
        VStack(alignment: .leading, spacing: SH.Space.xl) {
            HStack {
                Button("Answer") {}.buttonStyle(.shTouchPill(.primary))
                Button("Retry") {}.buttonStyle(.shTouchPill)
                Button("Edit") {}.buttonStyle(.shTouchPill(.edge))
                Button("Answer") {}.buttonStyle(.shTouchPill(.primary)).disabled(true)
            }
            SHTouchSegments("Kind", selection: $kind, options: [("Run", "Run"), ("Goal", "Goal")])
            Toggle("On", isOn: $on).toggleStyle(.shTouchSwitch)
            Button("Commit & push") {}.buttonStyle(.shTouchPrimary)
        }
        .padding(SH.Space.xl)
        .frame(width: 390)
    }
}
