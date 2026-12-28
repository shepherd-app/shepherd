import ShepherdCore
import ShepherdSessions
@testable import ShepherdApp

extension ShepherdViewModel {
    /// A thread in the space's own checkout, with `defaults` and no opening prompt.
    static func quickAgentConfig(for space: Space, defaults: AgentDefaults = AgentDefaults(model: nil, thinking: .medium)) -> NewAgentConfig {
        // A host starts nothing without a model somebody chose: the stub pi's, where the test names none.
        NewAgentConfig(spaceID: space.id, workingDirectory: space.path, model: defaults.model ?? "pi:anthropic/claude-opus-4-5",
                       thinking: defaults.thinking, initialPrompt: nil)
    }
}
