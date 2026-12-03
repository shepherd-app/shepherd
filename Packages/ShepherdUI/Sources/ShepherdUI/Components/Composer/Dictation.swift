import SwiftUI

// Dictation in the composer (DictationA, DictationAPhone boards): the mic button beside Send (inside the field on
// touch), and while listening a red recording dot, the microphone's live waveform and how long it has listened.

/// Dictation's measures (the Dictation boards).
public enum SHDictationMetrics {
    /// The recording dot.
    public static let dotSize: CGFloat = 8
    /// A waveform bar: 3pt wide, between 4 and 18pt tall, rounded.
    public static let barWidth: CGFloat = 3
    public static let barMinHeight: CGFloat = 4
    public static let barMaxHeight: CGFloat = 18
    #if os(macOS)
    /// The Mac's waveform: 22 bars 5pt apart.
    public static let barGap: CGFloat = 2
    public static let macBars = 22
    /// The mic button: the board's 28pt circle, its glyph 15pt.
    public static let buttonSize: CGFloat = SH.Height.controlM
    public static let glyphSize: CGFloat = 15
    #else
    /// Touch bars sit 7pt apart and fill the row.
    public static let barGap: CGFloat = 4
    public static let buttonSize: CGFloat = SH.Height.touch
    public static let glyphSize: CGFloat = 18
    #endif
}

/// The mic: a quiet glyph at rest; while listening the ink-filled circle Send wears, with the glyph on it. One image whose
/// fill changes, never a renamed symbol.
public struct SHDictationButton: View {
    let listening: Bool
    let action: () -> Void

    public init(listening: Bool, action: @escaping () -> Void) {
        self.listening = listening
        self.action = action
    }

    public var body: some View {
        let sh = Color.sh
        Button(action: action) {
            SHGlyph.dictation.image
                .font(.system(size: SHDictationMetrics.glyphSize, weight: .medium))
                .foregroundStyle(listening ? sh.textOnPrimary : sh.textSecondary)
                .frame(width: SHDictationMetrics.buttonSize, height: SHDictationMetrics.buttonSize)
                .background(Circle().fill(sh.primary).opacity(listening ? 1 : 0))
                .contentShape(Circle())
        }
        .buttonStyle(SHDictationButtonStyle())
        .shAnimation(.hover, value: listening)
        .accessibilityLabel(listening ? "Stop dictating and insert" : "Dictate")
        .accessibilityAddTraits(listening ? .isSelected : [])
    }
}

private struct SHDictationButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        SHDictationButtonFace(configuration: configuration)
    }
}

private struct SHDictationButtonFace: View {
    let configuration: ButtonStyleConfiguration
    @State private var hovering = false

    var body: some View {
        configuration.label
            .background(Circle().fill(Color.sh.bgHover).opacity(hovering || configuration.isPressed ? 1 : 0))
            .shAnimation(.hover, value: hovering)
            .onHover { hovering = $0 }
            .shFocusRingCircle()
            .shTouchTarget(height: SHDictationMetrics.buttonSize, width: SHDictationMetrics.buttonSize)
    }
}

/// The recording dot: the board's red, beside the waveform. Not a status: the word beside it is the time it has listened.
public struct SHRecordingDot: View {
    public init() {}

    public var body: some View {
        Circle().fill(Color.sh.failed)
            .frame(width: SHDictationMetrics.dotSize, height: SHDictationMetrics.dotSize)
            .accessibilityHidden(true)
    }
}

/// The microphone's last levels (0…1, newest last) as bars, newest at the trailing edge. `bars` fixes how many (the
/// Mac's 22); nil fills the width. Under Reduce Motion the bars stand still and only their height follows the voice.
public struct SHDictationWaveform: View {
    let levels: [Float]
    let bars: Int?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(levels: [Float], bars: Int? = nil) {
        self.levels = levels
        self.bars = bars
    }

    /// The width `count` bars take.
    public static func width(bars count: Int) -> CGFloat {
        CGFloat(count) * SHDictationMetrics.barWidth + CGFloat(max(0, count - 1)) * SHDictationMetrics.barGap
    }

    public var body: some View {
        let M = SHDictationMetrics.self
        Canvas { context, size in
            let pitch = M.barWidth + M.barGap
            let count = bars ?? max(1, Int((size.width + M.barGap) / pitch))
            let shown = Self.shown(levels, count: count, still: reduceMotion)
            for (index, level) in shown.enumerated() {
                let height = M.barMinHeight + CGFloat(level) * (M.barMaxHeight - M.barMinHeight)
                let rect = CGRect(x: CGFloat(index) * pitch, y: (size.height - height) / 2, width: M.barWidth, height: height)
                context.fill(Path(roundedRect: rect, cornerRadius: M.barWidth / 2), with: .color(Color.sh.textPrimary))
            }
        }
        .frame(width: bars.map(Self.width(bars:)), height: M.barMaxHeight)
        .frame(maxWidth: bars == nil ? .infinity : nil)
        .accessibilityHidden(true)
    }

    /// `count` bars from the levels: the newest `count` when there are that many, else the whole history stretched across
    /// every bar, so a wide row (iPad, Duo open) is never mostly flat. Standing still, every bar is the latest level shaped
    /// by a fixed contour.
    static func shown(_ levels: [Float], count: Int, still: Bool) -> [Float] {
        guard count > 0 else { return [] }
        if still {
            let latest = levels.last ?? 0
            return (0..<count).map { index in latest * Float(0.55 + 0.45 * abs(sin(Double(index) * 1.7))) }
        }
        guard !levels.isEmpty else { return Array(repeating: 0, count: count) }
        if levels.count >= count { return Array(levels.suffix(count)) }
        return (0..<count).map { index in levels[min(levels.count - 1, index * levels.count / count)] }
    }
}

#Preview("Dictation") {
    SHPreviewBoth {
        VStack(alignment: .leading, spacing: SH.Space.xl) {
            HStack(spacing: SH.Space.m) {
                SHRecordingDot()
                SHDictationWaveform(levels: (0..<36).map { Float(abs(sin(Double($0) * 0.9))) }, bars: 22)
                Text("0:07").font(.sh(.ui)).monospacedDigit().foregroundStyle(.sh.textSecondary)
            }
            HStack(spacing: SH.Space.m) {
                SHDictationButton(listening: false) {}
                SHDictationButton(listening: true) {}
            }
        }
        .padding()
    }
}
