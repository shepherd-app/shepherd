import ShepherdRemote
import ShepherdUI

// The shared loop rows drawn from the shared loop values, for the Mac's page and the iPhone's and iPad's.

extension LoopSuggestionRow {
    /// `act` runs the row's own action (Pick, Explore); `dismiss` asks why, then dismisses it.
    public init(_ line: LoopSuggestionLine, act: (() -> Void)?, dismiss: (() -> Void)?) {
        let tone: LoopPhraseTone = switch (line.action, line.tone) {
        case (.explore?, _): .action
        case (_, .quiet): .quiet
        case (_, .normal): .normal
        case (_, .attention): .attention
        case (_, .failed): .failed
        }
        self.init(number: line.number, title: line.title, detail: line.detail, evidence: line.evidence, status: line.status,
                  statusTone: tone, note: line.note, dimmed: line.dimmed, act: act, dismiss: dismiss)
    }
}

extension LoopStripStep {
    /// `linked`: the step shows its link ("Open thread") under its word.
    public init(_ cell: LoopStepCell, linked: Bool = true) {
        let state: State = switch cell.state {
        case .done: .done
        case .current: .current
        case .later: .later
        case .failed: .failed
        }
        self.init(cell.title, word: cell.word, state: state, attention: cell.attention, action: linked ? cell.actionTitle : nil)
    }
}
