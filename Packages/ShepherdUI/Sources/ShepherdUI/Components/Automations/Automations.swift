import SwiftUI

// Automations (MobileAutomations, iPadAutomations boards): a live run's card, an automation's
// switch and the chart of its latest runs. Plain values in; what a switch or a card does is the
// caller's.

/// The automation surfaces' own measures.
public enum SHAutomationMetrics {
    /// The runs chart's plot (the boards' 96pt).
    public static let chartHeight: CGFloat = 96
    /// Between two bars.
    public static let barSpacing: CGFloat = SH.Space.xs
    /// The widest a bar gets, so a few runs still read as bars.
    public static let barMaxWidth: CGFloat = 32
    /// A bar's top corners.
    public static let barRadius: CGFloat = SH.Radius.xs
    /// The switch as drawn (`.shSwitch`); touch grows its hit area.
    public static let switchSize = CGSize(width: 30, height: 18)
}

/// An automation's on/off switch, with an optional caption beside it. One button covers the
/// drawn switch and the caption, so its whole touch target (44pt on iOS) flips it once;
/// VoiceOver sees a toggle. A nil `toggle` draws it disabled.
public struct SHAutomationSwitch: View {
    let title: String
    let isOn: Bool
    let caption: String?
    let toggle: ((Bool) -> Void)?

    public init(_ title: String, isOn: Bool, caption: String? = nil, toggle: ((Bool) -> Void)?) {
        self.title = title
        self.isOn = isOn
        self.caption = caption
        self.toggle = toggle
    }

    public var body: some View {
        let binding = Binding(get: { isOn }, set: { toggle?($0) })
        Button { toggle?(!isOn) } label: {
            HStack(spacing: SH.Space.m) {
                Toggle(title, isOn: binding)
                    .toggleStyle(.shSwitch)
                    .labelsHidden()
                    .allowsHitTesting(false)
                if let caption {
                    Text(caption)
                        .font(.sh(.caption))
                        .foregroundStyle(Color.sh.textTertiary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .shTouchTarget(height: SHAutomationMetrics.switchSize.height,
                           width: caption == nil ? SHAutomationMetrics.switchSize.width : nil)
        }
        .buttonStyle(.plain)
        .disabled(toggle == nil)
        .accessibilityRepresentation { Toggle(title, isOn: binding) }
        .accessibilityHint("Starts a run when Shepherd starts")
    }
}

/// The latest runs as bars (iPadAutomations' "Last 14 runs"): oldest first, each as tall as its
/// run was long and colored by how it went, over the first run's date, what went other than
/// finished, and the last run's date. VoiceOver reads each bar.
public struct SHRunBars: View, Equatable {
    public struct Bar: Identifiable, Equatable, Sendable {
        public var id: String
        /// A share of the plot's height (0...1).
        public var height: Double
        public var state: AgentState
        /// "Sep 24 02:00, finished, 43s".
        public var label: String

        public init(id: String, height: Double, state: AgentState, label: String) {
            self.id = id
            self.height = height
            self.state = state
            self.label = label
        }
    }

    let bars: [Bar]
    let first: String?
    let summary: String?
    let last: String?

    public init(_ bars: [Bar], first: String? = nil, summary: String? = nil, last: String? = nil) {
        self.bars = bars
        self.first = first
        self.summary = summary
        self.last = last
    }

    /// "Last run" for one bar, "Last 14 runs" for more.
    static func title(runs: Int) -> String {
        runs == 1 ? "Last run" : "Last \(runs) runs"
    }

    public var body: some View {
        let sh = Color.sh
        VStack(alignment: .leading, spacing: SH.Space.s) {
            HStack {
                Text(Self.title(runs: bars.count).uppercased())
                    .font(.sh(.micro, weight: .regular))
                    .foregroundStyle(sh.textTertiary)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: SH.Space.s)
                Text("bar height = duration")
                    .font(.sh(.micro, weight: .regular))
                    .foregroundStyle(sh.textTertiary)
                    .accessibilityHidden(true)
            }
            // The bars take their width first and the room left goes between them, so the first and
            // the last stand over their dates.
            HStack(alignment: .bottom, spacing: 0) {
                ForEach(bars) { bar in
                    if bar.id != bars.first?.id { Spacer(minLength: SHAutomationMetrics.barSpacing) }
                    UnevenRoundedRectangle(topLeadingRadius: SHAutomationMetrics.barRadius,
                                           topTrailingRadius: SHAutomationMetrics.barRadius)
                        .fill(bar.state.color)
                        .frame(maxWidth: SHAutomationMetrics.barMaxWidth)
                        .frame(height: max(SH.Space.xxs, SHAutomationMetrics.chartHeight * min(1, max(0, bar.height))))
                        .accessibilityElement()
                        .accessibilityLabel(bar.label)
                        .layoutPriority(1)
                }
            }
            .frame(maxWidth: .infinity, minHeight: SHAutomationMetrics.chartHeight, maxHeight: SHAutomationMetrics.chartHeight,
                   alignment: .bottomLeading)
            .accessibilityElement(children: .contain)
            // The dates and what went other than finished share a line when they fit; otherwise
            // the summary takes its own line under the dates.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: SH.Space.s) {
                    Text(first ?? "").fixedSize()
                    Spacer(minLength: SH.Space.xs)
                    if let summary { Text(summary).fixedSize() }
                    Spacer(minLength: SH.Space.xs)
                    Text(last ?? "").fixedSize()
                }
                VStack(alignment: .leading, spacing: SH.Space.xxs) {
                    HStack(spacing: SH.Space.s) {
                        Text(first ?? "")
                        Spacer(minLength: SH.Space.xs)
                        Text(last ?? "")
                    }
                    if let summary { Text(summary) }
                }
            }
            .font(.sh(.micro, weight: .regular))
            .foregroundStyle(sh.textTertiary)
            .lineLimit(1)
        }
    }
}
