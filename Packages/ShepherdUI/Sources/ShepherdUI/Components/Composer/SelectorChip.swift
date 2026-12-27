import SwiftUI

/// A button style for a label that draws its own chrome (a chip, a row): it dims while pressed
/// and grows its hit area to the touch minimum without changing its layout.
public struct SHPressableStyle: ButtonStyle {
    let height: CGFloat

    public init(height: CGFloat = SH.Height.controlL) { self.height = height }

    public func makeBody(configuration: Configuration) -> some View {
        SHPressable(configuration: configuration, height: height)
    }
}

private struct SHPressable: View {
    let configuration: ButtonStyleConfiguration
    let height: CGFloat
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        let outset = max(0, (SH.Height.touch - height) / 2)
        configuration.label
            .opacity(configuration.isPressed ? 0.7 : 1)
            .shEnabledOpacity(enabled)
            .contentShape(.interaction, Rectangle().inset(by: -outset))
            .shAnimation(.hover, value: configuration.isPressed)
    }
}
