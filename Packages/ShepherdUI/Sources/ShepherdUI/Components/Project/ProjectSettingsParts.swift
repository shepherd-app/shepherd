import SwiftUI

/// The measures of the Project popup (the New project sheet's model and space choices) that no token already holds, taken from
/// the ProjectLead boards. Project settings themselves are drawn as Settings pages and use none of these.
public enum SHProjectSettingsMetrics {
    /// A board's 1pt line.
    public static let line: CGFloat = 1
    /// A popup draws in a 40pt slot: its 32pt control with 4pt above and below.
    public static let popupSlotMargin: CGFloat = 4
    /// Geist 13 in a 32pt control, 12pt before the value and 36pt after it, where the chevrons sit.
    public static let popupTrailing: CGFloat = 36
    /// The up-down chevrons, centered on the control as the boards' CSS places them (`top: 50%; translateY(-50%)`), 16.6pt from its
    /// right edge. The SF Symbol's own ink is 6.5 x 9.4pt, the one difference from the board's SVG.
    public static let chevronBox: CGFloat = 12
    public static let chevronTrailing: CGFloat = 10.45
    public static let chevronSize: CGFloat = 10
    /// A pressed button sinks half a point, as the shared button does (`SHButtonStyle`).
    public static let pressOffset: CGFloat = 0.5
}

/// The popup of Project settings (a model, Threads at once, Hosts, Add a space…): a native `Menu` drawn as the boards'
/// 32pt control in a 40pt slot, sized to its value, with its chevrons where the board puts them.
public struct SHProjectSettingsPopup<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    public init(_ title: String, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }

    public var body: some View {
        let sh = Color.sh
        let M = SHProjectSettingsMetrics.self
        let S = SHSettingsControlMetrics.self
        Menu(content: content) {
            Text(title)
                .font(.shSans(S.textSize))
                .foregroundStyle(sh.textPrimary)
                .lineLimit(1)
                .padding(.leading, S.popupLeading)
                .padding(.trailing, M.popupTrailing)
                .frame(height: S.controlHeight)
                .background(sh.bgRaised, in: RoundedRectangle(cornerRadius: S.radius))
                .overlay(alignment: .trailing) {
                    SHGlyph.popupChevrons.image
                        .font(.shSans(M.chevronSize))
                        .foregroundStyle(sh.textTertiary)
                        .frame(width: M.chevronBox, height: M.chevronBox)
                        .padding(.trailing, M.chevronTrailing)
                        .accessibilityHidden(true)
                }
                .shBorder(sh.lineStrong, radius: S.radius, width: M.line)
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityValue(title)
        .padding(.vertical, M.popupSlotMargin)
    }
}
