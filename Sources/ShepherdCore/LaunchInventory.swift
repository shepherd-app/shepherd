import Foundation

/// One host snapshot for new launches only. No defaults, persisted identities or credentials.
public struct LaunchInventory: Sendable {
    public enum Problem: Error, Equatable, Sendable, LocalizedError {
        case invalidModel, conflictingHarness, unknownHarness, disabled, notInstalled, incompatible
        case noModels, unavailable, checking, unknownThinking, unsupportedThinking, ambiguous

        public var errorDescription: String? {
            switch self {
            case .invalidModel: "Choose a model with its provider (provider/model)."
            case .conflictingHarness: "The model prefix and the selected harness disagree. Choose one harness."
            case .unknownHarness: "Choose a harness supported by this host."
            case .disabled: "Enable this harness in Settings or choose another."
            case .notInstalled: "Install or update this harness in Settings."
            case .incompatible: "Choose a harness that supports this kind of thread."
            case .noModels: "No models are available. Check the provider sign-in or local model setup."
            case .unavailable: "Check the provider sign-in or local setup and choose an available provider/model."
            case .checking: "Couldn’t verify the available models. Retry or specify a ready harness."
            case .unknownThinking: "Couldn’t verify reasoning support. Refresh the models or omit the level."
            case .unsupportedThinking: "Choose a reasoning level supported by this model."
            case .ambiguous: "Several harnesses offer this model. Specify harness:provider/model."
            }
        }
    }

    public struct Choice: Equatable, Sendable {
        public let engine: AgentEngine
        public let model: String
        /// nil means unknown, not all levels. A non-reasoning model offers only off.
        public let levels: [ThinkingLevel]?
        /// Unlike a legacy picker ID, this preserves an explicit Pi choice.
        public var qualified: String { engine.rawValue + ":" + model }

        public init(engine: AgentEngine, model: String, levels: [ThinkingLevel]?) {
            self.engine = engine
            self.model = model
            self.levels = levels
        }
    }

    public struct Resolution: Equatable, Sendable {
        public let choice: Choice
        public let thinking: ThinkingLevel?
    }

    public let choices: [Choice]
    public let problems: [AgentEngine: Problem]

    /// Absent for open-ended providers (Pi and custom harnesses). An unrelated
    /// outage, e.g. Codex when selecting a local model, cannot create ambiguity.
    private let providers: [AgentEngine: Set<String>]

    public init(choices: [Choice], problems: [AgentEngine: Problem] = [:], providers: [AgentEngine: Set<String>] = [:]) {
        self.providers = providers
        self.choices = choices.filter { problems[$0.engine] == nil && Self.valid($0.model) }
        self.problems = problems
    }

    private static func valid(_ model: String) -> Bool {
        guard let slash = model.firstIndex(of: "/"), slash != model.startIndex,
              model.index(after: slash) != model.endIndex, !model[..<slash].contains(":") else { return false }
        return model.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil
    }

    /// Validate before any potentially expensive host discovery.
    public static func request(_ model: String?, engine: AgentEngine?) throws(Problem) -> (engine: AgentEngine?, model: String) {
        guard let model else { throw .invalidModel }
        let parsed = AgentEngine.parseLaunch(model)
        guard valid(parsed.model) else { throw .invalidModel }
        if let engine, let prefix = parsed.engine, engine != prefix { throw .conflictingHarness }
        return (engine ?? parsed.engine, parsed.model)
    }

    /// Pass an explicit picker selection separately (including .pi for a bare legacy Pi row).
    /// A user preference breaks ties before a parent, but neither changes the provider/model.
    public func resolve(_ model: String?, engine: AgentEngine? = nil, thinking: ThinkingLevel? = nil,
                        preference: AgentEngine? = nil, parent: AgentEngine? = nil) throws(Problem) -> Resolution {
        let parsed = try Self.request(model, engine: engine)
        let required = parsed.engine
        if let required {
            if let problem = problems[required] { throw problem }
            guard choices.contains(where: { $0.engine == required }) else { throw .unknownHarness }
        }
        let exact = choices.filter { $0.model == parsed.model && (required == nil || $0.engine == required) }
        let matches = exact.filter { choice in
            guard let thinking else { return true }
            return choice.levels?.contains(thinking) == true
        }
        if required == nil {
            for hint in [preference, parent].compactMap({ $0 }) {
                if let match = matches.first(where: { $0.engine == hint }) {
                    return Resolution(choice: match, thinking: thinking)
                }
            }
        }
        guard matches.count <= 1 else { throw .ambiguous }
        // A failed probe is not evidence that another harness is the unique match.
        let provider = String(parsed.model.prefix { $0 != "/" })
        if required == nil, problems.contains(where: { id, problem in
            problem == .checking && providers[id]?.contains(provider) != false
        }) { throw .checking }
        if thinking != nil, exact.contains(where: { $0.levels == nil }) { throw .unknownThinking }
        guard let match = matches.first else { throw exact.isEmpty ? .unavailable : .unsupportedThinking }
        return Resolution(choice: match, thinking: thinking)
    }
}
