import SwiftUI

/// The Usage page's own measures (UsageA2, UsageA2-phone).
public enum SHUsageMetrics {
    /// A harness's square swatch (`.ud-dot`): 8pt, radius 2.
    public static let dot: CGFloat = 8
    public static let dotRadius: CGFloat = 2
    /// A limit window's bar (`.ud-bar`): 56 × 6 on the Mac, radius 3.
    public static let limitBarWidth: CGFloat = 56
    public static let limitBarHeight: CGFloat = 6
    public static let limitBarRadius: CGFloat = 3
    /// A share gauge (`.gex-tr .gauge`): 4pt tall.
    public static let gaugeHeight: CGFloat = 4
    /// The chart's dollar axis (`grid-template-columns:36px …`) and the gap between bars: 4 on the Mac, 2 on the phone.
    public static let axisWidth: CGFloat = 36
    public static let barGap: CGFloat = 4
    public static let phoneBarGap: CGFloat = 2
    /// The space the date labels take under the bars, which the axis's labels clear (`padding-bottom:20px`).
    public static let dateRow: CGFloat = 20
    /// A stat tile's figure (`.gex-stat b`: 26/600), its label (12.5), its small line and the tables' fine print (12).
    public static let statValue: CGFloat = 26
    public static let statLabel: CGFloat = 12.5
    public static let fine: CGFloat = 12
    /// A panel's title (`.gex-pnh b`: 14/600) and a table row's text (13).
    public static let panelTitle: CGFloat = 14
    public static let row: CGFloat = 13
    /// The phone's total (`.gex-big`: 28/600), its rows (14) and its card titles (15/600).
    public static let phoneTotal: CGFloat = 28
    public static let phoneRow: CGFloat = 14
    public static let phoneCardTitle: CGFloat = 15
}

/// A harness's swatch: an 8pt square with rounded corners in its color.
public struct SHUsageDot: View, Equatable {
    let color: Color

    public init(_ color: Color) { self.color = color }

    public var body: some View {
        RoundedRectangle(cornerRadius: SHUsageMetrics.dotRadius)
            .fill(color)
            .frame(width: SHUsageMetrics.dot, height: SHUsageMetrics.dot)
            .accessibilityHidden(true)
    }
}

/// A subscription window's bar: `fraction` filled in the primary text color, in lantern once it is over 80%.
public struct SHUsageLimitBar: View, Equatable {
    let fraction: Double
    let hot: Bool
    let width: CGFloat?

    /// `width` nil fills the space it is given (the phone's card).
    public init(fraction: Double, hot: Bool, width: CGFloat? = SHUsageMetrics.limitBarWidth) {
        self.fraction = fraction
        self.hot = hot
        self.width = width
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: SHUsageMetrics.limitBarRadius)
        shape.fill(Color.sh.bgSelected)
            .overlay(alignment: .leading) {
                GeometryReader { proxy in
                    Rectangle().fill(hot ? Color.sh.lantern : Color.sh.textPrimary)
                        .frame(width: proxy.size.width * min(1, max(0, fraction)))
                }
            }
            .clipShape(shape)
            .frame(width: width, height: SHUsageMetrics.limitBarHeight)
            .frame(maxWidth: width == nil ? .infinity : nil)
            .accessibilityHidden(true)
    }
}

/// Cost per day or hour: one bar per bucket, each harness's part stacked from the bottom, over a baseline; with the dollar axis
/// at its left and dates under it on the Mac.
public struct SHUsageBarChart: View, Equatable {
    public struct Segment: Equatable, Sendable {
        public var color: Color
        public var fraction: Double
        public init(color: Color, fraction: Double) {
            self.color = color
            self.fraction = fraction
        }
    }

    public struct Bar: Equatable, Identifiable, Sendable {
        public var id: Double
        /// Bottom first, each a part of the chart's height.
        public var segments: [Segment]
        /// "Sep 2, $14.20"
        public var spoken: String
        public init(id: Double, segments: [Segment], spoken: String) {
            self.id = id
            self.segments = segments
            self.spoken = spoken
        }
    }

    let bars: [Bar]
    /// Top first: "$24", "$16", "$8", "$0"; empty for no axis (the phone).
    let ticks: [String]
    /// Under the bars, spread evenly; empty for none.
    let dates: [String]
    let gap: CGFloat

    public init(bars: [Bar], ticks: [String] = [], dates: [String] = [], gap: CGFloat = SHUsageMetrics.barGap) {
        self.bars = bars
        self.ticks = ticks
        self.dates = dates
        self.gap = gap
    }

    public var body: some View {
        let sh = Color.sh
        HStack(alignment: .top, spacing: SH.Space.m) {
            if !ticks.isEmpty {
                VStack(alignment: .trailing, spacing: 0) {
                    ForEach(Array(ticks.enumerated()), id: \.offset) { index, tick in
                        if index > 0 { Spacer(minLength: 0) }
                        Text(tick)
                    }
                }
                .font(.shSans(SHUsageMetrics.fine))
                .foregroundStyle(sh.textTertiary)
                .lineLimit(1)
                // Wider than the board's column where larger text needs it, so a figure is never cut to "$…".
                .fixedSize(horizontal: true, vertical: false)
                .frame(minWidth: SHUsageMetrics.axisWidth, alignment: .trailing)
                .padding(.bottom, dates.isEmpty ? 0 : SHUsageMetrics.dateRow)
                .accessibilityHidden(true)
            }
            VStack(spacing: SH.Space.xs) {
                GeometryReader { proxy in
                    HStack(alignment: .bottom, spacing: gap) {
                        ForEach(bars) { bar in
                            VStack(spacing: 0) {
                                Spacer(minLength: 0)
                                ForEach(Array(bar.segments.enumerated().reversed()), id: \.offset) { _, segment in
                                    Rectangle().fill(segment.color)
                                        .frame(height: proxy.size.height * min(1, max(0, segment.fraction)))
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .accessibilityElement()
                            .accessibilityLabel(bar.spoken)
                        }
                    }
                }
                .overlay(alignment: .bottom) { SHHairline() }
                if !dates.isEmpty {
                    HStack(spacing: 0) {
                        ForEach(Array(dates.enumerated()), id: \.offset) { index, date in
                            if index > 0 { Spacer(minLength: SH.Space.s) }
                            Text(date)
                        }
                    }
                    .font(.shSans(SHUsageMetrics.fine))
                    .foregroundStyle(sh.textTertiary)
                    .lineLimit(1)
                    .accessibilityHidden(true)
                }
            }
        }
        .accessibilityElement(children: .contain)
    }
}

#Preview("Usage parts") {
    SHPreviewBoth {
        VStack(alignment: .leading, spacing: SH.Space.l) {
            HStack(spacing: SH.Space.s) {
                SHUsageDot(Color.sh.textPrimary)
                Text("Pi")
                SHUsageDot(Color.sh.running)
                Text("Kestrel")
                SHUsageDot(Color.sh.textTertiary)
                Text("Muse Code, estimated")
            }
            .font(.sh(.caption))
            HStack(spacing: SH.Space.s) {
                SHUsageLimitBar(fraction: 0.62, hot: false)
                SHUsageLimitBar(fraction: 0.86, hot: true)
            }
            SHUsageBarChart(
                bars: [0.55, 0.3, 0.8, 0.2, 0.25, 0.12, 0.2, 0.48].enumerated().map { index, x in
                    .init(id: Double(index), segments: [.init(color: Color.sh.textPrimary, fraction: x * 0.56),
                                                        .init(color: Color.sh.running, fraction: x * 0.24),
                                                        .init(color: Color.sh.textTertiary, fraction: x * 0.09)], spoken: "Day \(index)")
                },
                ticks: ["$24", "$16", "$8", "$0"], dates: ["Aug 26", "Sep 2", "Sep 9", "Sep 16", "Sep 24"])
            .frame(height: 160)
        }
        .padding(SH.Space.l)
        .frame(width: 420)
    }
}
