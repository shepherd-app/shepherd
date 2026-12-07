import SwiftUI
import Testing
@testable import ShepherdUI

/// The destination pages' table: fixed columns keep their width and flexible ones share what is
/// left by their shares, after the gaps (the boards' `2fr 76px 76px 1.15fr`, 16pt gaps).
@Suite("Page components")
struct PageComponentTests {
    private let columns: [SHTableColumns.Column] = [.flex(2), .fixed(76), .fixed(76), .flex(1.15)]

    @Test(arguments: [CGFloat(1000), 400])
    func flexibleColumnsShareWhatTheFixedOnesLeave(total: CGFloat) {
        let widths = SHTableColumns.widths(columns, spacing: 16, total: total)
        #expect(widths.count == 4)
        #expect(widths[1] == 76 && widths[2] == 76, "fixed columns keep their width")
        #expect(abs(widths.reduce(0, +) + 3 * 16 - total) < 0.01, "the columns and their gaps fill the row: \(widths)")
        #expect(abs(widths[0] / widths[3] - 2 / 1.15) < 0.001, "flexible columns split what is left by their shares: \(widths)")
    }

    @Test func tooNarrowLeavesFlexibleColumnsEmptyAndFixedOnesWhole() {
        #expect(SHTableColumns.widths(columns, spacing: 16, total: 100) == [0, 76, 76, 0])
        #expect(SHTableColumns.widths([], spacing: 16, total: 100).isEmpty)
    }
}
