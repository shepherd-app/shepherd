import Foundation
import ShepherdCore
import ShepherdProtocol

/// The model picker's harness rail and its lists (HarnessPicker boards: PickerMac, PickerPhone, PickerIPad): Recent, then each
/// harness that is on; the models of the one showing by provider; a search across every harness, grouped "Pi · Anthropic", with
/// each harness's count in the rail. A harness on with nothing signed in says so ("Sign in"). An existing thread's picker keeps
/// to its own harness (`lockedTo`): the others dim, and search and Recent cover its models alone. Pure: the Mac, iPad and iPhone
/// draw what it derives.
public struct HarnessModelPicker: Equatable, Sendable {
    /// A harness that is on, as the rail names it ("Pi", "Kestrel").
    public struct Harness: Equatable, Sendable, Identifiable {
        public var id: AgentEngine
        public var name: String

        public init(id: AgentEngine, name: String) {
            self.id = id
            self.name = name
        }

        public init(_ id: AgentEngine) { self.init(id: id, name: HarnessModelPicker.name(of: id)) }
    }

    /// A model as listed (`AgentEngine.qualified`: pi's bare, another harness's led by its id), what the row draws beside it.
    public struct Entry: Equatable, Sendable {
        public var id: String
        public var context: String?
        /// It offers a raised service tier (Fast).
        public var fast: Bool

        public init(id: String, context: String? = nil, fast: Bool = false) {
            self.id = id
            self.context = context
            self.fast = fast
        }
    }

    public enum Tab: Hashable, Sendable {
        case recent
        case harness(AgentEngine)
    }

    /// One place in the rail: Recent, or a harness with its search count, "Sign in" while it has no model, or dimmed in an
    /// existing thread of another harness.
    public struct RailItem: Equatable, Sendable, Identifiable {
        public var tab: Tab
        public var title: String
        /// How many models a search finds there; nil with no search.
        public var count: Int?
        /// On, with no model to offer: nothing is signed in.
        public var signIn: Bool
        /// An existing thread's picker: another harness, which only a new thread can use.
        public var locked: Bool
        public var id: Tab { tab }

        /// Why a dimmed harness can't be chosen (its tooltip).
        public var help: String? { locked ? "Start a new thread to use \(title)" : nil }
    }

    /// A model's row: its short name (the whole id where another of its section has the same one), the context and the bolt.
    public struct Row: Equatable, Sendable, Identifiable {
        /// As listed: what a pick passes on.
        public var id: String
        public var title: String
        public var context: String?
        public var fast: Bool
        public var isCurrent: Bool
    }

    public struct Section: Equatable, Sendable, Identifiable {
        public var id: String
        public var title: String
        public var rows: [Row]
    }

    struct Model: Equatable, Sendable {
        var entry: Entry
        var engine: AgentEngine
        /// The provider as the harness names it ("anthropic").
        var provider: String
        /// The provider as a header names it ("Anthropic"); "openai" and "openai-codex" are both "OpenAI".
        var providerTitle: String
        /// The id without its harness, lowercased: what a search matches.
        var key: String
    }

    /// Every harness that is on, pi first, in the rail's order.
    public let harnesses: [Harness]
    /// The only harness an existing thread can use; nil in New thread.
    public let lockedTo: AgentEngine?
    let models: [Model]

    /// `entries` in the host's order. `on` names the harnesses that are on where it is known (This Mac's Settings ▸ Harnesses),
    /// so one with nothing signed in still shows; else the harnesses are the ones `entries` list, and pi when they list none.
    public init(entries: [Entry], on: [Harness]? = nil, lockedTo: AgentEngine? = nil) {
        models = entries.map { entry in
            let (engine, bare) = AgentEngine.parse(entry.id)
            let provider = NativeModelChoices.provider(bare)
            return Model(entry: entry, engine: engine, provider: provider, providerTitle: NativeTurnError.providerName(provider),
                         key: bare.lowercased())
        }
        var harnesses = on ?? []
        for model in models where !harnesses.contains(where: { $0.id == model.engine }) { harnesses.append(Harness(model.engine)) }
        if let lockedTo, !harnesses.contains(where: { $0.id == lockedTo }) { harnesses.append(Harness(lockedTo)) }
        if harnesses.isEmpty { harnesses = [Harness(.pi)] }
        // pi first, as the rail lists it; the others keep their order.
        self.harnesses = harnesses.filter { $0.id == .pi } + harnesses.filter { $0.id != .pi }
        self.lockedTo = lockedTo
    }

    /// The listing's models with what their rows show (`ModelListing.contexts`, `serviceTiers`).
    public init(listing: ModelListing, on: [Harness]? = nil, lockedTo: AgentEngine? = nil) {
        self.init(entries: listing.models.map {
            Entry(id: $0, context: listing.contexts?[$0], fast: (listing.serviceTiers?[$0] ?? []).contains { $0 != ServiceTier.standard.rawValue })
        }, on: on, lockedTo: lockedTo)
    }

    /// "Pi", "Kestrel"; another as its id, capitalized.
    public static func name(of engine: AgentEngine) -> String {
        engine == .pi ? "Pi" : engine.rawValue.prefix(1).uppercased() + engine.rawValue.dropFirst()
    }

    public func name(of engine: AgentEngine) -> String { harnesses.first { $0.id == engine }?.name ?? Self.name(of: engine) }

    /// The harnesses search and Recent cover: an existing thread's own, else every one.
    private var scope: [AgentEngine] { lockedTo.map { [$0] } ?? harnesses.map(\.id) }

    /// Whether `engine` has a model to offer.
    public func offersModels(_ engine: AgentEngine) -> Bool { models.contains { $0.engine == engine } }

    /// Each word typed appears in the model's id (without its harness), ignoring case: ids join words with hyphens, people
    /// type spaces.
    private static func words(_ query: String) -> [String] { query.lowercased().split(separator: " ").map(String.init) }

    private static func matches(_ model: Model, _ words: [String]) -> Bool { words.allSatisfy { model.key.contains($0) } }

    /// Recent, then each harness; with a search, how many it finds in each.
    public func rail(query: String = "") -> [RailItem] {
        let words = Self.words(query)
        return [RailItem(tab: .recent, title: "Recent", count: nil, signIn: false, locked: false)] + harnesses.map { harness in
            let locked = lockedTo.map { $0 != harness.id } ?? false
            let count = words.isEmpty || locked ? nil : models.filter { $0.engine == harness.id && Self.matches($0, words) }.count
            return RailItem(tab: .harness(harness.id), title: harness.name, count: count, signIn: !offersModels(harness.id) && !locked,
                            locked: locked)
        }
    }

    /// Where the picker opens: the current model's harness (an existing thread's own), else the first with a model.
    public func openingTab(current: String?) -> Tab {
        if let lockedTo { return .harness(lockedTo) }
        if let current, !current.isEmpty {
            let engine = AgentEngine.parse(current).engine
            if harnesses.contains(where: { $0.id == engine }) { return .harness(engine) }
        }
        return .harness(harnesses.first { offersModels($0.id) }?.id ?? harnesses[0].id)
    }

    /// The tabs ←/→ step through: Recent and each harness the picker may use.
    public var tabs: [Tab] { [.recent] + harnesses.filter { lockedTo == nil || $0.id == lockedTo }.map { .harness($0.id) } }

    /// The tab `step` places from `tab` (held at the ends).
    public func tab(from tab: Tab, by step: Int) -> Tab {
        let tabs = tabs
        guard let index = tabs.firstIndex(of: tab) else { return tabs.first ?? tab }
        return tabs[min(max(0, index + step), tabs.count - 1)]
    }

    /// What the list shows. A search covers every harness in scope, its sections led by their harness where more than one is;
    /// else a harness's models by provider, or Recent's (the `recent` ids still offered, newest first) by harness and provider.
    public func sections(tab: Tab, query: String = "", recent: [String] = [], current: String?) -> [Section] {
        let words = Self.words(query)
        let scope = scope
        if !words.isEmpty {
            return group(models.filter { scope.contains($0.engine) && Self.matches($0, words) }, named: scope.count > 1, current: current)
        }
        switch tab {
        case .harness(let engine):
            guard scope.contains(engine) else { return [] }
            return group(models.filter { $0.engine == engine }, named: false, current: current)
        case .recent:
            let byID = Dictionary(models.map { ($0.entry.id, $0) }, uniquingKeysWith: { first, _ in first })
            var seen = Set<String>()
            let picked = recent.compactMap { id -> Model? in
                guard seen.insert(id).inserted, let model = byID[id], scope.contains(model.engine) else { return nil }
                return model
            }
            return group(picked, named: scope.count > 1, current: current)
        }
    }

    /// `models` in sections by harness and provider title, in the order each first appears.
    private func group(_ models: [Model], named: Bool, current: String?) -> [Section] {
        var order: [String] = []
        var titles: [String: String] = [:]
        var members: [String: [Model]] = [:]
        for model in models {
            let key = model.engine.rawValue + "|" + model.providerTitle
            if members[key] == nil {
                order.append(key)
                titles[key] = named ? name(of: model.engine) + " · " + model.providerTitle : model.providerTitle
            }
            members[key, default: []].append(model)
        }
        return order.map { key in
            let group = members[key] ?? []
            var names: [String: Int] = [:]
            for model in group { names[NativeModelChoices.shortName(model.key), default: 0] += 1 }
            return Section(id: key, title: titles[key] ?? key, rows: group.map { model in
                let bare = AgentEngine.parse(model.entry.id).model
                let short = NativeModelChoices.shortName(bare)
                return Row(id: model.entry.id, title: (names[short.lowercased()] ?? 0) > 1 ? bare : short, context: model.entry.context,
                           fast: model.entry.fast, isCurrent: model.entry.id == current)
            })
        }
    }

    /// What an empty harness's page says (PickerMacEmpty): the title, and how its models come.
    public static func emptyTitle(_ name: String) -> String { "Nothing signed in for \(name)" }

    public static func emptyMessage(_ engine: AgentEngine, name: String) -> String {
        engine == .kestrel
            ? "\(name) runs models from the providers you sign in to: OpenAI with ChatGPT, Google Cloud, or an API key."
            : "\(name) runs models from the providers you sign in to, or an API key."
    }

    /// The empty page's action, and the list's last row.
    public static func settingsTitle(_ name: String) -> String { "Open Settings ▸ \(name)" }
    public static let signInRow = "Sign in to another provider…"
}

extension ModelListing {
    /// pi's models, then every other harness's that New thread offers (`newThreadModels`, led by their harness): what a thread's
    /// picker reads to offer a thread on another harness its own.
    public var everyHarness: ModelListing {
        var listing = self
        let others = (newThreadModels ?? []).filter { AgentEngine.parse($0).engine != .pi && !models.contains($0) }
        listing.models = models + others
        return listing
    }

    /// The models of `engine` alone, as it knows them (without its lead), with what the pickers show of each: what a thread on
    /// that harness may switch to. pi's are `models`.
    public func models(of engine: AgentEngine) -> ModelListing {
        guard engine != .pi else { return self }
        let listed = (newThreadModels ?? []).filter { AgentEngine.parse($0).engine == engine }
        func bare(_ id: String) -> String { AgentEngine.parse(id).model }
        func keyed<Value>(_ map: [String: Value]?) -> [String: Value]? {
            guard let map else { return nil }
            var mine: [String: Value] = [:]
            for id in listed { if let value = map[id] { mine[bare(id)] = value } }
            return mine
        }
        var listing = ModelListing(models: listed.map(bare), defaultModel: listed.first.map(bare))
        listing.withoutThinking = withoutThinking.map { plain in listed.filter(plain.contains).map(bare) }
        listing.thinkingLevels = keyed(thinkingLevels)
        listing.serviceTiers = keyed(serviceTiers)
        listing.contexts = keyed(contexts)
        listing.withoutImages = withoutImages.map { blind in listed.filter(blind.contains).map(bare) }
        return listing
    }
}
