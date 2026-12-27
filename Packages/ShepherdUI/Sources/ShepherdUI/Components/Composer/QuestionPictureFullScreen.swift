#if os(macOS)
import SwiftUI

// AskFullMac: one option's picture over the whole window. A top bar (the question, the options as tabs, zoom,
// "Pick this" for another option than the picked one, "Exit full screen esc") over the picture's stage. The tabs
// only change what is looked at; nothing here answers the question.

public enum SHQuestionFullScreenMetrics {
    /// The top bar: 52pt, its text past the window's controls.
    public static let barHeight: CGFloat = 52
    public static let lightsInset: CGFloat = 84
    /// Under this width the question goes, the tabs not in view are their numbers alone and Exit is one word.
    public static let narrowWidth: CGFloat = 900
    public static let buttonHeight: CGFloat = 30
    /// The zoom capsule's segments.
    public static let segmentHeight: CGFloat = 24
    public static let segmentMinWidth: CGFloat = 28
    public static let segmentGlyph: CGFloat = 10
}

public struct SHQuestionPictureFullScreen: View {
    let question: String
    let options: [SHQuestionDockOption]
    let looking: Int
    let picked: Int?
    /// The sharpest drawing of the option looked at that is at hand; nil while there is none.
    let image: CGImage?
    @Binding var zoom: SHPictureZoom
    let look: (Int) -> Void
    /// Makes the option looked at the pick and leaves; nil where picks can't be taken.
    let pick: (() -> Void)?
    let exit: () -> Void
    @State private var width: CGFloat = 0
    @State private var stage = CGSize.zero

    public init(question: String, options: [SHQuestionDockOption], looking: Int, picked: Int?, image: CGImage?,
                zoom: Binding<SHPictureZoom>, look: @escaping (Int) -> Void, pick: (() -> Void)?, exit: @escaping () -> Void) {
        self.question = question
        self.options = options
        self.looking = looking
        self.picked = picked
        self.image = image
        _zoom = zoom
        self.look = look
        self.pick = pick
        self.exit = exit
    }

    private var narrow: Bool { width > 0 && width < SHQuestionFullScreenMetrics.narrowWidth }
    private var option: SHQuestionDockOption? { options.first { $0.number == looking } ?? options.first }

    public var body: some View {
        let sh = Color.sh
        VStack(spacing: 0) {
            bar
            SHHairline()
            ZStack {
                sh.bgSunken
                if let image {
                    SHZoomablePicture(image: image, zoom: $zoom, inset: SHPictureStageMetrics.macInset,
                                      label: "Picture of \(option?.title ?? "")")
                        // Each option is its own picture: it opens centred.
                        .id(looking)
                } else {
                    SHQuestionPictureField(picture: (option?.hasPicture ?? false) ? .loading : nil, hasPicture: option?.hasPicture ?? false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .onGeometryChange(for: CGSize.self) { $0.size } action: { stage = $0 }
        }
        .background(sh.bgWindow)
        // Nothing under the window-filling view takes a click.
        .contentShape(Rectangle())
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityLabel("\(question) Picture, full screen")
    }

    private var bar: some View {
        let sh = Color.sh
        let M = SHQuestionFullScreenMetrics.self
        return HStack(spacing: SH.Space.s) {
            if !narrow {
                Text(SHProseInline.unrouted(question)).font(.sh(.ui, weight: .semibold)).foregroundStyle(sh.textPrimary)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            ViewThatFits(in: .horizontal) {
                tabs
                ScrollView(.horizontal) { tabs }.scrollIndicators(.never)
            }
            .layoutPriority(1)
            if narrow { Spacer(minLength: 0) }
            zoomControl.layoutPriority(2)
            if let pick, looking != picked {
                Button("Pick this", action: pick)
                    .buttonStyle(SHQuestionOutlinePill())
                    .help("Pick \(option?.title ?? "this option") and go back to the question")
                    .layoutPriority(2)
            }
            Button(action: exit) {
                HStack(spacing: SH.Space.s) {
                    Text(narrow ? "Exit" : "Exit full screen")
                    Text("esc").font(.sh(.caption)).foregroundStyle(sh.textTertiary)
                }
            }
            .buttonStyle(SHQuestionOutlinePill())
            .accessibilityLabel("Exit full screen")
            .help("Exit full screen (Esc)")
            .layoutPriority(2)
        }
        .padding(.leading, M.lightsInset)
        .padding(.trailing, SH.Space.l)
        .frame(height: M.barHeight)
        .background {
            sh.bgRaised
                .contentShape(Rectangle())
                .gesture(WindowDragGesture())
        }
    }

    private var tabs: some View {
        HStack(spacing: SH.Space.s) {
            ForEach(options) { option in
                SHQuestionPictureTab(option: option, current: option.number == looking, picked: picked == option.number,
                                     titled: !narrow || option.number == looking) { look(option.number) }
            }
        }
        .padding(SHQuestionPictureMetrics.tabLine)
    }

    /// − Fit 100% +.
    private var zoomControl: some View {
        let M = SHQuestionFullScreenMetrics.self
        let natural = image.map { SHPictureZoom.natural(width: $0.width, height: $0.height) }
        let room = CGSize(width: stage.width - 2 * SHPictureStageMetrics.macInset, height: stage.height - 2 * SHPictureStageMetrics.macInset)
        func step(closer: Bool) {
            guard let natural else { return }
            zoom = zoom.stepped(closer: closer, natural: natural, room: room)
        }
        return HStack(spacing: 0) {
            SHQuestionZoomSegment(label: "Zoom out", selected: false, action: { step(closer: false) }) {
                Image(systemName: "minus").font(.system(size: M.segmentGlyph, weight: .medium))
            }
            SHQuestionZoomSegment(label: "Fit", selected: zoom == .fit, action: { zoom = .fit }) { Text("Fit") }
            SHQuestionZoomSegment(label: "100%", selected: zoom == .actual, action: { zoom = .actual }) { Text("100%") }
            SHQuestionZoomSegment(label: "Zoom in", selected: false, action: { step(closer: true) }) {
                Image(systemName: "plus").font(.system(size: M.segmentGlyph, weight: .medium))
            }
        }
        .padding(.horizontal, SH.Space.xxs)
        .frame(height: M.buttonHeight)
        .shBorder(Color.sh.lineSubtle, in: Capsule())
        .disabled(image == nil)
        .shEnabledOpacity(image != nil)
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Zoom")
    }
}

/// One segment of the zoom capsule.
private struct SHQuestionZoomSegment<Content: View>: View {
    let label: String
    let selected: Bool
    let action: () -> Void
    @ViewBuilder let content: Content
    @State private var hovering = false

    var body: some View {
        let sh = Color.sh
        let M = SHQuestionFullScreenMetrics.self
        Button(action: action) {
            content
                .font(.sh(.caption))
                .foregroundStyle(selected ? sh.textPrimary : sh.textSecondary)
                .padding(.horizontal, SH.Space.m)
                .frame(minWidth: M.segmentMinWidth)
                .frame(height: M.segmentHeight)
                .background(selected ? sh.bgSelected : hovering ? sh.bgHover : .clear, in: Capsule())
                .contentShape(Capsule())
                .shFocusRing(radius: M.segmentHeight / 2)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A 30pt pill with a line round it, on the card's fill (AskFullMac's `fq-out`): the full screen's own actions
/// and the dock's "Full screen".
struct SHQuestionOutlinePill: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Pill(configuration: configuration) }

    private struct Pill: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isEnabled) private var enabled
        @State private var hovering = false

        var body: some View {
            let sh = Color.sh
            configuration.label
                .font(.sh(.ui))
                .lineLimit(1)
                .foregroundStyle(sh.textPrimary)
                .padding(.horizontal, SH.Space.l)
                .frame(height: SHQuestionFullScreenMetrics.buttonHeight)
                .background(configuration.isPressed ? sh.bgSelected : hovering ? sh.bgHover : sh.bgRaised, in: Capsule())
                .shBorder(sh.lineSubtle, in: Capsule())
                .shEnabledOpacity(enabled)
                .contentShape(Capsule())
                .onHover { hovering = $0 }
                .shAnimation(.hover, value: hovering)
                .shFocusRing(radius: SHQuestionFullScreenMetrics.buttonHeight / 2)
                .fixedSize()
        }
    }
}
#endif
