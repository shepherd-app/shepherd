import Foundation
import ShepherdCore
import ShepherdProtocol

/// Whether a new thread can start on the model its form holds, from what its host lists, and what to do when it can't
/// (HarnessReadyMac, HarnessReadyTouch, HarnessReadyReasons). A choice that can't run stays, with why: nothing is ever picked
/// in its place. Pure: the Mac, iPhone and iPad draw the same value, and Send asks the same one.
public struct NewThreadReadiness: Equatable, Sendable {
    public enum Action: Hashable, Sendable {
        /// Settings ▸ Harnesses on the thread's host.
        case setUpHarnesses
        case signIn(AgentEngine, provider: String?)
        case turnOn(AgentEngine)
        case install(AgentEngine)
        case chooseModel
        case chooseThinking
        /// One harness of several that offer the saved model, as its picker lists it.
        case use(String)
        /// Asks the host's harnesses for their models again.
        case tryAgain

        public var title: String {
            switch self {
            case .setUpHarnesses: "Set up harnesses"
            case .signIn(_, let provider): provider.map { "Sign in to \($0)" } ?? "Sign in to a provider"
            case .turnOn(let engine): "Turn on \(HarnessModelPicker.name(of: engine))"
            case .install(let engine): "Install \(HarnessModelPicker.name(of: engine))"
            case .chooseModel: "Choose model"
            case .chooseThinking: "Choose thinking level"
            case .use(let model): "Use \(HarnessModelPicker.name(of: AgentEngine.parse(model).engine))"
            case .tryAgain: "Try again"
            }
        }
    }

    /// The card by the composer: what is wrong, in a line, and its actions, the first the way to keep the choice.
    public struct Card: Equatable, Sendable {
        public var title: String
        public var message: String
        public var actions: [Action]
    }

    /// nil when the form only waits for a model to be picked.
    public var card: Card?
    /// The model on the chip can't run: the chip carries a warning. Otherwise it reads "Choose model".
    public var keepsChoice: Bool
    /// Beside the harness in the picker's rail, and on the saved model's row there ("Needs sign-in").
    public var rowNote: String?

    /// Why Send is off, for its help and an accessibility hint.
    public var blocker: String { card?.title ?? Self.pickModel }
    public static let pickModel = "Choose a model that can run"

    /// The form's model and where it came from.
    public struct Choice: Equatable, Sendable {
        /// As listed: pi's bare, another harness's led by its id; empty when nothing was ever chosen.
        public var model: String
        /// A row somebody picked, now or for the last thread. A saved default without a harness isn't one: it can name several.
        public var picked: Bool
        /// The level saved in Settings, while neither it nor the model was changed here.
        public var savedThinking: ThinkingLevel?
        /// An explicit request survives a model change, including to a model without thinking.
        public var requestedThinking: ThinkingLevel?

        public init(model: String, picked: Bool, savedThinking: ThinkingLevel? = nil, requestedThinking: ThinkingLevel? = nil) {
            let model = model.trimmingCharacters(in: .whitespaces)
            // "pi:x" says pi outright, which its bare row alone doesn't.
            let named = AgentEngine.parseLaunch(model)
            self.model = named.engine == .pi ? named.model : model
            self.picked = picked || named.engine == .pi
            self.savedThinking = savedThinking
            self.requestedThinking = requestedThinking
        }
    }

    /// Only a verified offer admits a start. A bare listing (pi-only, then and now) confirms a pi row; an older
    /// harness-aware one without per-harness problems falls back to what its other fields say (`problem(of:)`).
    /// `host` is the Mac by name; `installs` where this client can install a harness there (that Mac's own app).
    public init?(_ choice: Choice, listing: ModelListing?, levels: [ThinkingLevel] = [], host: String, installs: Bool) {
        guard let listing, listing.harnessProblems != nil || listing.enabledHarnesses != nil ||
                (listing.newThreadModels == nil && listing.enabledHarnesses == nil && listing.failedHarnesses == nil) else {
            self.init(card: Card(title: "Couldn’t verify models on \(host)", message: "Try loading the models again.",
                                 actions: [.tryAgain]), keepsChoice: !choice.model.isEmpty)
            return
        }
        let offered = listing.forNewThreads.models
        guard !choice.model.isEmpty else {
            self.init(card: offered.isEmpty ? Self.nothingRuns(listing, host: host, installs: installs) : nil, keepsChoice: false)
            return
        }
        let engine = AgentEngine.parse(choice.model).engine, bare = AgentEngine.parse(choice.model).model
        let name = HarnessModelPicker.name(of: engine)
        let model = NewThreadRules.shortModel(bare)
        let subject = choice.picked ? "This thread uses" : "New threads use"

        // A failed refresh may retain rows from disk for display, not admission.
        let failed = listing.failedHarnesses?.contains(engine.rawValue) == true
        let problem: HarnessProblem? = failed ? .unreadable : listing.problem(of: engine)
        if problem == nil, offered.contains(choice.model),
           listing.harnessProblems != nil || listing.enabledHarnesses != nil || engine == .pi {
            if !choice.picked, AgentEngine.parseLaunch(choice.model).engine == nil {
                let sources = offered.filter { AgentEngine.parse($0).model == bare }
                if sources.count > 1 {
                    let names = sources.map { HarnessModelPicker.name(of: AgentEngine.parse($0).engine) }
                    let all = names.count == 2 ? "\(names[0]) and \(names[1]) both offer" : "\(names.formatted(.list(type: .and))) all offer"
                    self.init(card: Card(title: "\(all) \(model)", message: "Choose which one runs this thread.", actions: sources.map(Action.use)),
                              keepsChoice: true)
                    return
                }
            }
            // Only an inherited level can disappear on a model without thinking.
            guard let level = choice.requestedThinking ?? (levels.isEmpty ? nil : choice.savedThinking),
                  !levels.contains(level) else { return nil }
            self.init(card: Card(title: "\(model) doesn’t offer \(level.title) thinking",
                                 message: levels.isEmpty ? "Choose a model that offers this level." : "It offers \(levels.map(\.title).formatted(.list(type: .and))).",
                                 actions: levels.isEmpty ? [.chooseModel] : [.chooseThinking, .chooseModel]), keepsChoice: true)
            return
        }

        let provider = Self.provider(of: bare)
        switch problem {
        case .off:
            self.init(card: Card(title: "\(name) is off on \(host)",
                                 message: "\(subject) \(model) on \(name). Turn it on to keep it, or choose another model for this thread.",
                                 actions: [.turnOn(engine), .chooseModel]), keepsChoice: true, rowNote: "Off")
        case .notInstalled:
            self.init(card: Card(title: "\(name) isn’t installed on \(host)",
                                 message: "\(subject) \(model) on \(name). Install it on \(host), or choose another model for this thread.",
                                 actions: (installs ? [.install(engine)] : []) + [.chooseModel]), keepsChoice: true, rowNote: "Not installed")
        case .unreadable:
            self.init(card: Card(title: "Couldn’t load \(name)’s models",
                                 message: "\(name) on \(host) didn’t answer. Your choice, \(model), is kept.",
                                 actions: [.tryAgain, .chooseModel]), keepsChoice: true, rowNote: "Not loaded")
        case .signedOut:
            self = Self.signedOut(engine, name: name, provider: provider, model: model, subject: subject, host: host)
        case nil:
            // It runs, but not this. With nothing else from the model's provider, that provider isn't signed in there.
            let siblings = offered.contains { AgentEngine.parse($0).engine == engine && Self.provider(of: AgentEngine.parse($0).model) == provider }
            if siblings {
                self.init(card: Card(title: "\(name) no longer offers \(model)",
                                     message: choice.picked ? "Nothing was picked in its place." : "New threads use it by default. Nothing was picked in its place.",
                                     actions: [.chooseModel]), keepsChoice: true, rowNote: "Not offered")
            } else {
                self = Self.signedOut(engine, name: name, provider: provider, model: model, subject: subject, host: host)
            }
        }
    }

    private init(card: Card?, keepsChoice: Bool, rowNote: String? = nil) {
        self.card = card
        self.keepsChoice = keepsChoice
        self.rowNote = rowNote
    }

    private static func signedOut(_ engine: AgentEngine, name: String, provider: String?, model: String, subject: String, host: String) -> Self {
        Self(card: Card(title: provider.map { "\(name) isn’t signed in to \($0) on \(host)" } ?? "\(name) isn’t signed in on \(host)",
                        message: "\(subject) \(model) on \(name). Sign in to keep it, or choose another model for this thread.",
                        actions: [.signIn(engine, provider: provider), .chooseModel]), keepsChoice: true, rowNote: "Needs sign-in")
    }

    /// Nothing is chosen and nothing could be.
    private static func nothingRuns(_ listing: ModelListing, host: String, installs: Bool) -> Card {
        let on = (listing.enabledHarnesses ?? [AgentEngine.pi.rawValue]).map { AgentEngine(rawValue: $0) }
            .filter { listing.problem(of: $0).map { $0 == .signedOut || $0 == .unreadable } ?? true }
        guard let first = on.first else {
            return Card(title: "No harness is set up on \(host)",
                        message: installs ? "A harness runs your threads. Turn one on and its models show here. Your message stays in the composer."
                            : "Turn on a harness that’s installed on \(host). To install another, use Shepherd on that Mac.",
                        actions: [.setUpHarnesses])
        }
        if let unread = on.first(where: { listing.problem(of: $0) == .unreadable }) {
            let name = HarnessModelPicker.name(of: unread)
            return Card(title: "Couldn’t load \(name)’s models", message: "\(name) on \(host) didn’t answer.", actions: [.tryAgain, .setUpHarnesses])
        }
        let names = on.map { HarnessModelPicker.name(of: $0) }
        return Card(title: "No model can run on \(host)",
                    message: names.count == 1 ? "\(names[0]) is on, but isn’t signed in to a provider."
                        : "\(names.formatted(.list(type: .and))) are on, but aren’t signed in to a provider.",
                    actions: on.count == 1 ? [.signIn(first, provider: nil), .setUpHarnesses] : [.setUpHarnesses])
    }

    /// "OpenAI" of "openai/gpt-6"; nil for an id that names none.
    static func provider(of model: String) -> String? {
        guard let slash = model.firstIndex(of: "/"), slash != model.startIndex else { return nil }
        return NativeTurnError.providerName(String(model[..<slash]))
    }

    /// The model a creation request names for `model`, as the form holds it: a row of pi's says so to a host that otherwise finds
    /// its bare id on several harnesses. An older host knows it by the bare id alone.
    public static func launchModel(_ model: String, listing: ModelListing?) -> String {
        guard !model.isEmpty, listing?.harnessProblems != nil, AgentEngine.parseLaunch(model).engine == nil else { return model }
        return AgentEngine.pi.rawValue + ":" + model
    }
}
