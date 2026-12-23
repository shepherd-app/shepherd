import SwiftUI
import ShepherdUI

/// The Usage page (UsageA2) and its price sheet (UsageA2-price).
extension AppLayout {
    /// The page body's inset (`.gex-us`: 8 16 16 28) and the gap between its panels.
    static let usageTop: CGFloat = SH.Space.m
    static let usageLeading: CGFloat = 28
    static let usageTrailing: CGFloat = SH.Space.xl
    static let usageBottom: CGFloat = SH.Space.xl
    static let usageGap: CGFloat = SH.Space.xl
    /// A tile's and a panel's padding (14 16).
    static let usagePanelVertical: CGFloat = 14
    static let usagePanelHorizontal: CGFloat = SH.Space.xl
    /// Under a panel's title (10) and between the legend's items (14).
    static let usagePanelHeadGap: CGFloat = 10
    static let usageLegendGap: CGFloat = 14
    /// The chart's height (260).
    static let usageChartHeight: CGFloat = 260
    /// By harness: the share gauge 120 wide in its 150 column, Tokens and Cache hit 80, Cost 90, the rest to the name (1) and
    /// the limits (1.6).
    static let usageHarnessColumns: [SHTableColumns.Column] = [.flex(1), .fixed(150), .fixed(80), .fixed(80), .fixed(90), .flex(1.6)]
    static let usageShareGauge: CGFloat = 120
    /// A harness row's padding above and below (`--space-m`) and the limits' indent (`--space-xl`).
    static let usageHarnessRowVertical: CGFloat = SH.Space.m
    static let usageLimitsIndent: CGFloat = SH.Space.xl
    /// By model (`1.7fr 1fr 64 72 72`) and By space (`1fr 64 80`), with rows 38 tall and the head 26.
    static let usageModelColumns: [SHTableColumns.Column] = [.flex(1.7), .flex(1), .fixed(64), .fixed(72), .fixed(72)]
    static let usageSpaceColumns: [SHTableColumns.Column] = [.flex(1), .fixed(64), .fixed(80)]
    static let usageTableGap: CGFloat = SH.Space.l
    static let usageRowHeight: CGFloat = 38
    static let usageHeadHeight: CGFloat = 26
    static let usageRowInset: CGFloat = SH.Space.s
    /// The two tables side by side: By model 1.35 to By space's 1.
    static let usageModelShare: CGFloat = 1.35
    /// The price sheet: 440 wide, its four fields two to a row.
    static let usagePriceWidth: CGFloat = 440
}
