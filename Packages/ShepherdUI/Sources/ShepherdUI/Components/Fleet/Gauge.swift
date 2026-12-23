import SwiftUI

/// A rounded gauge: `fraction` of the track in `color`.
public struct SHGauge: View {
    let fraction: Double
    let color: Color
    let height: CGFloat

    public init(fraction: Double, color: Color, height: CGFloat) {
        self.fraction = fraction
        self.color = color
        self.height = height
    }

    public var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: SH.Radius.xs).fill(Color.sh.lineSubtle)
                RoundedRectangle(cornerRadius: SH.Radius.xs).fill(color)
                    .frame(width: proxy.size.width * min(1, max(0, fraction)))
            }
        }
        .frame(height: height)
        .shComponentAnimation(.content, value: fraction)
        .accessibilityHidden(true)
    }
}
