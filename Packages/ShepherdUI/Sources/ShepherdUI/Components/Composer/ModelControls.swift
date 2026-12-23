import SwiftUI

private typealias Metrics = SHHarnessPickerMetrics

/// The phone sheet and the two popovers use the same model-supplied choices. The phone
/// has no search-field keyboard zones, so it owns its own scrub state.
#if os(iOS)
public struct SHModelSheetControls: View {
    let thinking: [SHThinkingOption]
    let currentThinking: String?
    let speeds: [SHSpeedOption]
    let currentSpeed: String
    let enabled: Bool
    let chooseThinking: (String) -> Void
    let chooseSpeed: (String) -> Void
    @State private var scrub = SHMeterScrub()

    public init(thinking: [SHThinkingOption], currentThinking: String?, speeds: [SHSpeedOption], currentSpeed: String,
                enabled: Bool, chooseThinking: @escaping (String) -> Void, chooseSpeed: @escaping (String) -> Void) {
        self.thinking = thinking
        self.currentThinking = currentThinking
        self.speeds = speeds
        self.currentSpeed = currentSpeed
        self.enabled = enabled
        self.chooseThinking = chooseThinking
        self.chooseSpeed = chooseSpeed
    }

    public var body: some View {
        VStack(spacing: SH.Space.m) {
            if !thinking.isEmpty {
                SHThinkingMeter(options: thinking, current: currentThinking, enabled: enabled, scrub: $scrub, choose: chooseThinking)
            }
            if !speeds.isEmpty {
                SHSpeedControl(options: speeds, current: currentSpeed, enabled: enabled, choose: chooseSpeed)
            }
        }
    }
}
#endif

/// Keep a preview separate from the model: a scrub sends at most one request, on release.
struct SHMeterScrub: Equatable {
    private(set) var preview: String?
    private(set) var cancelled = false

    static func index(x: CGFloat, width: CGFloat, count: Int) -> Int? {
        guard width > 0, count > 0 else { return nil }
        return min(count - 1, Int(min(1, max(0, x / width)) * CGFloat(count)))
    }

    mutating func move(to id: String) {
        if !cancelled { preview = id }
    }

    mutating func cancel() -> Bool {
        guard preview != nil else { return false }
        preview = nil
        cancelled = true
        return true
    }

    mutating func finish(at id: String) -> String? {
        defer { self = Self() }
        return cancelled ? nil : id
    }
}

private struct SHSettingName: View {
    let title: String
    var flexible = false

    var body: some View {
        Text(title).foregroundStyle(Color.sh.textSecondary)
            .fixedSize()
            .frame(minWidth: flexible ? nil : Metrics.settingsLabelWidth, maxWidth: Metrics.settingsLabelWidth, alignment: .leading)
            .accessibilityHidden(true)
    }
}

struct SHThinkingMeter: View {
    let options: [SHThinkingOption]
    let current: String?
    let enabled: Bool
    var focused = false
    var highlighted: Int?
    @Binding var scrub: SHMeterScrub
    let choose: (String) -> Void
    @State private var hover: String?
    @GestureState private var dragging = false

    var body: some View {
        let label = SHSettingName(title: "Thinking")
        let target = scrub.preview ?? (scrub.cancelled ? nil : hover)
        let selected = options.firstIndex { $0.id == current }
        let preview = options.firstIndex { $0.id == target } ?? highlighted
        let shown = (preview ?? selected).map { options[$0].id }
        let name = ZStack(alignment: .trailing) {
            // Reserve the longest name so a changing preview cannot move the hit targets.
            ForEach(options) { option in
                Text(option.title).opacity(option.id == shown ? 1 : 0)
            }
            if shown == nil { Text("—") }
        }
        .fixedSize().accessibilityHidden(true)
        .foregroundStyle(scrub.preview != nil || preview == nil || preview == selected ? Color.sh.textPrimary : Color.sh.textSecondary)
        let meter = track(selected: selected, preview: preview)
        ViewThatFits(in: .horizontal) {
            HStack(spacing: SH.Space.m) {
                label
                meter.frame(minWidth: CGFloat(options.count) * SH.Height.controlS)
                name
            }
            VStack(spacing: SH.Space.xxs) {
                HStack { label; Spacer(minLength: SH.Space.xs); name }
                meter
            }
        }
        .font(.shSans(Metrics.segmentSize))
        // The value and its bars must change in the same frame, even inside an animated composer.
        .transaction { $0.animation = nil }
        .shEnabledOpacity(enabled)
        .disabled(!enabled)
        .onChange(of: dragging) { _, active in
            if !active { scrub = SHMeterScrub() }
        }
        // A stationary pointer must not mask a keyboard choice or a host correction.
        .onChange(of: current) { _, _ in hover = nil }
        .onChange(of: options) { _, _ in resetPreview() }
        .onChange(of: enabled) { _, _ in resetPreview() }
        .onDisappear { hover = nil; scrub = SHMeterScrub() }
    }

    private func resetPreview() {
        hover = nil
        _ = scrub.cancel()
    }

    private func track(selected: Int?, preview: Int?) -> some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            HStack(spacing: 0) {
                ForEach(Array(options.enumerated()), id: \.element.id) { index, option in
                    let on = index <= (preview ?? selected ?? -1)
                    let wouldChange = preview != nil && on != (index <= (selected ?? -1))
                    let fill = wouldChange && scrub.preview == nil ? Color.sh.lanternTint : on ? Color.sh.lantern : Color.sh.bgSelected
                    ZStack {
                        if option.id == "off" {
                            Circle().strokeBorder(index == (preview ?? selected) ? Color.sh.lantern : Color.sh.textTertiary, lineWidth: SH.Space.xxs)
                                .frame(width: SH.Space.m, height: SH.Space.m)
                        } else {
                            RoundedRectangle(cornerRadius: SH.Space.xxs).fill(fill)
                                .frame(height: Metrics.barHeight).padding(.horizontal, SH.Space.xxs / 2)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .help(option.note ?? option.title)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(option.title)
                    .accessibilityAddTraits(selected == index ? [.isButton, .isSelected] : .isButton)
                    .accessibilityAction { if enabled { choose(option.id) } }
                    .id("Thinking:\(option.id)")
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                if case .active(let point) = phase, enabled, let id = level(at: point.x, width: width) { hover = id }
                else { hover = nil }
            }
            .gesture(DragGesture(minimumDistance: 0)
                .updating($dragging) { _, active, _ in active = true }
                .onChanged { value in
                    if enabled, let id = level(at: value.location.x, width: width) { scrub.move(to: id) }
                }
                .onEnded { value in
                    hover = nil
                    guard enabled, abs(value.location.y - geometry.size.height / 2) <= SH.Height.touch,
                          let id = level(at: value.location.x, width: width) else {
                        scrub = SHMeterScrub()
                        return
                    }
                    if let result = scrub.finish(at: id) { choose(result) }
                })
            .overlay {
                if focused || highlighted != nil {
                    RoundedRectangle(cornerRadius: SH.Radius.s).strokeBorder(Color.sh.focusRing, lineWidth: SH.Space.xxs).allowsHitTesting(false)
                }
            }
            .accessibilityElement(children: .contain).accessibilityLabel("Thinking")
            .accessibilityValue(selected.map { options[$0].title } ?? "—")
        }
        .frame(height: Metrics.settingHeight)
    }

    private func level(at x: CGFloat, width: CGFloat) -> String? {
        SHMeterScrub.index(x: x, width: width, count: options.count).map { options[$0].id }
    }
}

struct SHSpeedControl: View {
    let options: [SHSpeedOption]
    let current: String
    let enabled: Bool
    var focused = false
    var highlighted: Int?
    let choose: (String) -> Void

    var body: some View {
        HStack(spacing: SH.Space.m) {
            SHSettingName(title: "Speed", flexible: true)
            if options.count == 2, let fast = options.first(where: \.boosted), let standard = options.first(where: { !$0.boosted }) {
                let isFast = current == fast.id
                let change = { if enabled { choose(isFast ? standard.id : fast.id) } }
                HStack(spacing: SH.Space.xs) {
                    HStack(spacing: SH.Space.xs) {
                        SHGlyph.fastBolt.image.font(.system(size: Metrics.boltSize, weight: .medium))
                            .frame(width: SH.Space.m)
                        Text(fast.title).fixedSize()
                        Spacer(minLength: 0)
                        if let highlighted, options.indices.contains(highlighted) {
                            Text(options[highlighted].title).foregroundStyle(Color.sh.textSecondary)
                        }
                    }
                    .frame(minHeight: Metrics.settingHeight).contentShape(Rectangle())
                    .onTapGesture(perform: change)
                    Toggle(fast.title, isOn: Binding(get: { isFast }, set: { on in
                        if enabled { choose(on ? fast.id : standard.id) }
                    }))
                    .labelsHidden()
                    #if os(macOS)
                    .toggleStyle(SHSwitchToggleStyle(lantern: true))
                    #else
                    .toggleStyle(.switch).tint(Color.sh.lantern)
                    #endif
                    .focusable(false)
                }
                .help(fast.detail)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(fast.title)
                .accessibilityValue(isFast ? fast.title : standard.title)
                .accessibilityHint(fast.detail)
                .accessibilityAddTraits(.isToggle)
                .accessibilityAction { change() }
            } else {
                ForEach(options) { option in
                    Button { if enabled { choose(option.id) } } label: {
                        HStack(spacing: SH.Space.xs) {
                            if option.boosted { SHFastBolt() }
                            Text(option.title)
                        }
                        .frame(maxWidth: .infinity, minHeight: Metrics.settingHeight).contentShape(Rectangle())
                    }
                        .buttonStyle(.plain).help(option.detail)
                        .foregroundStyle(current == option.id ? Color.sh.lanternText : Color.sh.textSecondary)
                        .accessibilityAddTraits(current == option.id ? .isSelected : [])
                }
            }
        }
        .font(.shSans(Metrics.segmentSize)).foregroundStyle(Color.sh.textPrimary)
        .frame(minHeight: Metrics.settingHeight)
        .overlay {
            if focused || highlighted != nil { RoundedRectangle(cornerRadius: SH.Radius.s).strokeBorder(Color.sh.focusRing, lineWidth: SH.Space.xxs).allowsHitTesting(false) }
        }
        .disabled(!enabled).shEnabledOpacity(enabled)
        .accessibilityElement(children: .contain).accessibilityLabel("Speed")
    }
}

extension SHHarnessPickerMetrics {
    #if os(macOS)
    static let settingHeight = SH.Height.controlS
    static let barHeight = SH.Space.s
    #else
    static let settingHeight = SH.Height.touch
    static let barHeight = SH.Space.m
    #endif
}
