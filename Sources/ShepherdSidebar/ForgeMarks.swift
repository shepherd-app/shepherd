import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

// How Issues & PRs' states look, on every platform.

extension ForgeTone {
    /// Every tone but merged is the agent state of its name.
    public var agentState: AgentState? { AgentState(rawValue: rawValue) }
    /// Merged has no agent state: it draws in the syntax keyword's purple, as the boards do.
    @MainActor public var color: Color { agentState?.color ?? Color.sh.synKeyword }
    @MainActor public var textColor: Color { agentState?.textColor ?? Color.sh.synKeyword }
    @MainActor public var fill: Color { agentState?.tint ?? Color.sh.bgSelected }
}

/// A row's state dot.
public struct ForgeDot: View {
    let tone: ForgeTone

    public init(tone: ForgeTone) { self.tone = tone }

    public var body: some View {
        Circle().fill(tone.color).frame(width: SHPageMetrics.dot, height: SHPageMetrics.dot).accessibilityHidden(true)
    }
}

/// A row's trailing mark: the tone's dot, "⇡ #31" for the pull request an issue waits on, or a word.
public struct ForgeRowMarkView: View {
    let mark: ForgeRowMark

    public init(mark: ForgeRowMark) { self.mark = mark }

    public var body: some View {
        switch mark {
        case .none: EmptyView()
        case .dot(let tone): ForgeDot(tone: tone)
        case .pullRequest(let number):
            HStack(spacing: SH.Space.xxs) {
                Image(systemName: ForgeSymbol.pullRequest).accessibilityHidden(true)
                Text("#\(number)")
            }
            .fixedSize()
        case .word(let word): Text(word).lineLimit(1).fixedSize()
        }
    }
}
