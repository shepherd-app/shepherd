import ShepherdCore
import ShepherdRemote
import ShepherdUI

// The host's lifecycles projected onto Shepherd Design's one status enum, which drives every pill,
// dot and glyph (the Mac's AgentStateMapping, for the phone).
extension AgentState {
    /// An agent's reported status: working runs, blocked needs you.
    init(_ status: AgentStatus) {
        switch status {
        case .working: self = .running
        case .blocked: self = .attention
        case .done: self = .done
        case .idle: self = .idle
        }
    }
}
