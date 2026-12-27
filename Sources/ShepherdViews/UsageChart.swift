import ShepherdRemote
import ShepherdUI
import SwiftUI

@MainActor
extension UsageTone {
    /// The harness's color: Pi in the primary text color, Kestrel in running blue, the rest tertiary.
    public var color: Color {
        switch self {
        case .primary: Color.sh.textPrimary
        case .running: Color.sh.running
        case .tertiary: Color.sh.textTertiary
        }
    }
}

@MainActor
extension UsagePage.Bar {
    public var chart: SHUsageBarChart.Bar {
        .init(id: id, segments: segments.map { .init(color: $0.tone.color, fraction: $0.fraction) }, spoken: spoken)
    }
}
