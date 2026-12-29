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
            case .unknownThinking: "This harness hasn’t reported reasoning levels for this model. Omit the level or choose a model with known support."
            case .unsupportedThinking: "Choose a reasoning level supported by this model."
            case .ambiguous: "Several harnesses offer this model. Specify harness:provider/model."
            }
        }
    }

    public struct Choice: Equatable, Sendable {
        public let engine: AgentEngine
        public let model: String
        /// Display only. Launch routing always uses the exact model ID.
        public let name: String?
        /// nil means unknown, not all levels. A non-reasoning model offers only off.
        public let levels: [ThinkingLevel]?
        /// Unlike a legacy picker ID, this preserves an explicit Pi choice.
        public var qualified: String { engine.rawValue + ":" + model }

        public init(engine: AgentEngine, model: String, levels: [ThinkingLevel]?, name: String? = nil) {
            self.name = name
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
    /// A user preference pins an otherwise unqualified request. Only the parent is a hint.
    public func resolve(_ model: String?, engine: AgentEngine? = nil, thinking: ThinkingLevel? = nil,
                        preference: AgentEngine? = nil, parent: AgentEngine? = nil) throws(Problem) -> Resolution {
        let parsed = try Self.request(model, engine: engine)
        // Select the billing route before checking explicit effort. nil leaves effort to the harness.
        let choice = try route(parsed.model, required: parsed.engine ?? preference, parent: parent)
        if let thinking {
            guard let levels = choice.levels else { throw .unknownThinking }
            guard levels.contains(thinking) else { throw .unsupportedThinking }
        }
        return Resolution(choice: choice, thinking: thinking)
    }

    private func route(_ model: String, required: AgentEngine?, parent: AgentEngine?) throws(Problem) -> Choice {
        if let required {
            if let problem = problems[required] { throw problem }
            guard choices.contains(where: { $0.engine == required }) else { throw .unknownHarness }
            guard let match = choices.first(where: { $0.engine == required && $0.model == model }) else { throw .unavailable }
            return match
        }
        let matches = choices.filter { $0.model == model }
        if let parent, let match = matches.first(where: { $0.engine == parent }) { return match }
        guard matches.count <= 1 else { throw .ambiguous }
        // A failed probe is not evidence that another harness is the unique match.
        let provider = String(model.prefix { $0 != "/" })
        if problems.contains(where: { id, problem in
            problem == .checking && providers[id]?.contains(provider) != false
        }) { throw .checking }
        guard let match = matches.first else { throw .unavailable }
        return match
    }
}
