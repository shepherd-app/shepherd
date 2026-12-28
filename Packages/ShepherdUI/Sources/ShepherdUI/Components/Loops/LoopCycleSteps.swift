import SwiftUI

// A cycle's five steps (LoopCycle): Suggest, Solutions, Pick, Build and Reflect side by side, a
// bar over each (strong once done, the accent over the one the cycle is on), what each says,
// and its link (Open thread, Pick an option, Retry step).

/// One step as the strip draws it.
public struct LoopStripStep: Equatable, Identifiable, Sendable {
    public enum State: Equatable, Sendable { case done, current, later, failed }

    public var id: String { title }
    public var title: String
    /// "Done, 4m", "Waits on you".
    public var word: String
    public var state: State
    /// Waits on you: the word in the attention color.
    public var attention: Bool
    /// "Open thread", "Pick an option".
    public var action: String?

    public init(_ title: String, word: String, state: State, attention: Bool = false, action: String? = nil) {
        self.title = title
        self.word = word
        self.state = state
        self.attention = attention
        self.action = action
    }
}

public struct LoopCycleSteps: View {
    /// How a step's bar is drawn.
    public enum Bar: Equatable, Sendable { case done, current, later, failed }

    let steps: [LoopStripStep]
    let act: (Int) -> Void

    /// `act` gets the index of the step whose link was clicked.
    public init(_ steps: [LoopStripStep], act: @escaping (Int) -> Void) {
        self.steps = steps
        self.act = act
    }

    /// Each step's bar: exactly one current one at most, the first the cycle is on.
    public static func bars(_ steps: [LoopStripStep]) -> [Bar] {
        var seen = false
        return steps.map { step in
            switch step.state {
            case .done: return .done
            case .failed: return .failed
            case .later: return .later
            case .current:
                if seen { return .later }
                seen = true
                return .current
            }
        }
    }

    public var body: some View {
        let bars = Self.bars(steps)
        HStack(alignment: .top, spacing: SH.Space.l) {
            ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                VStack(alignment: .leading, spacing: SH.Space.xs) {
                    Rectangle()
                        .fill(color(bars[index]))
                        .frame(height: SHLoopMetrics.stepBar)
                        .padding(.bottom, SH.Space.m)
                    Text(step.title)
                        .font(.sh(.ui, weight: .medium))
                        .foregroundStyle(step.state == .later ? Color.sh.textSecondary : Color.sh.textPrimary)
                        .lineLimit(1)
                    Text(step.word)
                        .font(.sh(.ui, weight: .regular))
                        .foregroundStyle(wordColor(step))
                        .lineLimit(step.state == .failed ? nil : 2)
                        .fixedSize(horizontal: false, vertical: true)
                    if let action = step.action {
                        Button(action) { act(index) }
                            .buttonStyle(.shLink(color: Color.sh.textSecondary, font: .sh(.ui, weight: .regular)))
                            .padding(.top, SH.Space.xs)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("\(step.title), \(step.word)")
            }
        }
    }

    private func color(_ bar: Bar) -> Color {
        switch bar {
        case .done: Color.sh.textSecondary
        case .current: Color.sh.lanternText
        case .failed: Color.sh.failed
        case .later: Color.sh.lineStrong
        }
    }

    private func wordColor(_ step: LoopStripStep) -> Color {
        if step.attention { return Color.sh.lanternText }
        switch step.state {
        case .failed: return Color.sh.failed
        case .later: return Color.sh.textTertiary
        case .done, .current: return Color.sh.textSecondary
        }
    }
}
