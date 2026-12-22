import Foundation
import ShepherdRemote
import ShepherdUI

// The thread details card's subagent rows as values, derived the same way for the Mac and the iPhone and iPad
// (`SHDetailsSubagentRow` draws them on both).

extension NativeTrayRow {
    /// The row as the card draws it: a live run's time, else its state in words ("Waiting on parent", "Done");
    /// only a failure has a color.
    public var detailsValue: SHDetailsSubagent {
        let state: SHDetailsSubagent.State = switch phase {
        case .running: since.map { .elapsed(since: Date(timeIntervalSince1970: $0 / 1000)) } ?? .word(nativeRunPhaseLabel(.running))
        case .failed: .failed(nativeRunPhaseLabel(.failed))
        default: .word(nativeRunPhaseLabel(phase))
        }
        return SHDetailsSubagent(id: id, name: name, role: role, detail: detailsLine, state: state, accessibilityLabel: accessibilityLabel)
    }
}
