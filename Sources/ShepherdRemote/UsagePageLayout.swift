import Foundation

/// How the iPad's and iPhone Duo's Usage page lays out in the width its column actually has, which the sidebar, the side bars and
/// the text size all take from: a regular size class alone says nothing about that (a Duo's column beside the sidebar is about
/// 500pt). Widths are the page's content, inside its gutters.
public struct UsagePageLayout: Equatable, Sendable {
    /// Cost, Tokens, Cache hit and Threads side by side: four, two, or one.
    public let tileColumns: Int
    /// By harness as the Mac's columns; else a card per harness.
    public let harnessTable: Bool
    /// By model beside By space; else one under the other.
    public let pairsTables: Bool
    /// The period picker says "30 d": a quarter of `width` is too narrow for "30 days" at this text size.
    public let shortPeriods: Bool

    /// `textScale` is how much larger than the default the reader's text is drawn: larger text needs as much more room.
    public init(width: Double, textScale: Double = 1) {
        shortPeriods = width > 0 && width / 4 < 64 * textScale
        let width = width / max(1, textScale)
        tileColumns = width >= 600 ? 4 : width >= 280 ? 2 : 1
        harnessTable = width >= 700
        pairsTables = width >= 700
    }
}
