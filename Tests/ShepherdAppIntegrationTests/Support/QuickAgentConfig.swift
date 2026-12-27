import ShepherdCore
import ShepherdSessions
@testable import ShepherdApp

extension ShepherdViewModel {
    /// A thread in the space's own checkout, with `defaults` and no opening prompt.
    static func quickAgentConfig(for space: Space, defaults: AgentDefaults = AgentDefaults(model: nil, thinking: .medium)) -> NewAgentConfig {
        NewAgentConfig(spaceID: space.id, workingDirectory: space.path, model: defaults.model,
                       thinking: defaults.thinking, initialPrompt: nil)
    }
}
