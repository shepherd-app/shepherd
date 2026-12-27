import SwiftUI

/// The native search field drawn by the Settings boards: the 28pt sunken navigation field (no border).
public struct SHSettingsSearchField: View {
    let placeholder: String
    @Binding var text: String
    @FocusState private var focused: Bool
    @Environment(\.isEnabled) private var enabled

    public init(_ placeholder: String, text: Binding<String>) {
        self.placeholder = placeholder
        _text = text
    }

    public var body: some View {
        let radius = SHSettingsControlMetrics.searchRadius
        HStack(spacing: SH.Space.m) {
            SHGlyph.Settings.search.image.foregroundStyle(Color.sh.textTertiary).accessibilityHidden(true)
            TextField("", text: $text, prompt: Text(placeholder).foregroundStyle(Color.sh.textTertiary))
                .textFieldStyle(.plain).font(.shSans(SHSettingsControlMetrics.textSize))
                .foregroundStyle(Color.sh.textPrimary).tint(Color.sh.lantern)
                .focused($focused).accessibilityLabel(placeholder)
            if text.isEmpty {
                Text("⌘F").font(.shSans(SHTextStyle.caption.size)).foregroundStyle(Color.sh.textTertiary).accessibilityHidden(true)
            } else {
                Button { text = "" } label: {
                    Image(systemName: "xmark").font(.shSans(SHTextStyle.micro.size))
                        .foregroundStyle(Color.sh.textTertiary)
                        .frame(width: SH.Height.controlS, height: SH.Height.controlS).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel("Clear search")
            }
        }.padding(.horizontal, SHSettingsControlMetrics.fieldPadding + SHSettingsNavMetrics.borderWidth)
            .frame(height: SHSettingsNavMetrics.searchHeight)
            .background(Color.sh.bgHover, in: RoundedRectangle(cornerRadius: radius))
            .shFocusRing(focused, radius: radius, color: Color.sh.running)
            .shEnabledOpacity(enabled)
    }
}
