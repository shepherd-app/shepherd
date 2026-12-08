import ShepherdProtocol
import Testing
@testable import ShepherdApp

/// The composer's control row says one status at a time: "Starting…" while the agent boots,
/// "Sending…" while pi has yet to accept a message, never both.
@Suite("Composer status")
struct ComposerStatusTests {
    private func row(starting: Bool, busy: Bool) -> ComposerControlsModel {
        ComposerControlsModel(
            active: true, canAttach: true, attachFull: false, model: "claude-opus", modelChangeable: true, modelEnabled: true,
            modelsOpen: false, thinking: "high", thinkingShown: true, thinkingEnabled: true, speed: .standard, speedShown: false,
            speedEnabled: false, startingShown: starting, busy: busy, stops: false, sendMenu: false, sendRinged: false,
            contextOpen: false, actionEnabled: !busy, actionHelp: "Send")
    }

    /// The labels the row draws: the one beside the chips, and the one in Send's place.
    private func labels(_ model: ComposerControlsModel) -> [String] {
        (model.startingLabelShown ? ["Starting…"] : []) + (model.busy ? [model.waitLabel] : [])
    }

    @Test func aSendWhileTheAgentStartsShowsOneStatusThenSending() {
        // Starting, nothing sent.
        #expect(labels(row(starting: true, busy: false)) == ["Starting…"])
        // A message sent while pi still boots: one status, and it says the agent is starting.
        #expect(labels(row(starting: true, busy: true)) == ["Starting…"])
        // pi is up and has yet to accept it.
        #expect(labels(row(starting: false, busy: true)) == ["Sending…"])
        // Accepted.
        #expect(labels(row(starting: false, busy: false)).isEmpty)
    }
}
