import Foundation
import ShepherdCore
import ShepherdProtocol

/// The model picker's harness rail and its lists (HarnessPicker boards: PickerMac, PickerPhone, PickerIPad): Recent, then each
/// harness that is on; the models of the one showing by provider; a search across every harness, grouped "Pi · Anthropic", with
/// each harness's count in the rail. A harness on with nothing signed in says so ("Sign in"). New thread's and an existing
/// thread's are the same: a thread switches harness with its model. Pure: the Mac, iPad and iPhone draw what it derives.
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
        /// What its harness calls it (`ModelListing.names`); nil where it names it by id.
        public var name: String?

        public init(id: String, context: String? = nil, fast: Bool = false, name: String? = nil) {
            self.id = id
            self.context = context
            self.fast = fast
            self.name = name
        }
    }

    public enum Tab: Hashable, Sendable {
        case recent
        case harness(AgentEngine)
    }

    /// One place in the rail: Recent, or a harness with its search count, or "Sign in" while it has no model.
    public struct RailItem: Equatable, Sendable, Identifiable {
        public var tab: Tab
        public var title: String
        /// How many models a search finds there; nil with no search.
        public var count: Int?
        /// On, with no model to offer: nothing is signed in, as far as its host knows.
        public var signIn: Bool
        /// Why the form's model there can't run ("Needs sign-in").
        public var warning: String?
        public var id: Tab { tab }
    }

    /// A model's row: the name its harness gives it, else its short id (the whole id where another of its section reads the
    /// same), the context and the bolt.
    public struct Row: Equatable, Sendable, Identifiable {
        /// As listed: what a pick passes on.
        public var id: String
        public var title: String
        /// What its harness calls it (`Entry.name`); nil where it says none or another of its section has the same name.
        public var name: String?
        public var context: String?
        public var fast: Bool
        public var isCurrent: Bool
        /// The form's model, which can't run now: `context` says why, and a pick does nothing.
        public var unavailable = false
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
        /// The id without its harness and the model's name, lowercased: what a search matches.
        var key: String
    }

    /// Every harness that is on, pi first, in the rail's order.
    public private(set) var harnesses: [Harness]
    /// Why the form can't start on the model it holds (`keeping`), and that model.
    public private(set) var card: NewThreadReadiness.Card?
    private var kept: Entry?
    private var keptNote: String?
    let models: [Model]
    /// The harnesses whose models their host couldn't read (`ModelListing.failedHarnesses`).
    let failed: Set<AgentEngine>
    private let museEmptyReason: ModelListing.MuseEmptyReason?

    /// `entries` in the host's order. `on` names the harnesses that are on where it is known (This Mac's Settings ▸ Harnesses),
    /// so one with nothing signed in still shows; else the harnesses are the ones `entries` list, and pi when they list none.
    public init(entries: [Entry], on: [Harness]? = nil, failed: Set<AgentEngine> = [],
                museEmptyReason: ModelListing.MuseEmptyReason? = nil) {
        self.museEmptyReason = failed.contains(.muse) ? nil : museEmptyReason
        self.failed = failed
        models = entries.map { entry in
            let (engine, bare) = AgentEngine.parse(entry.id)
            let provider = Self.provider(of: bare, on: engine, name: entry.name)
            return Model(entry: entry, engine: engine, provider: provider, providerTitle: NativeTurnError.providerName(provider),
                         key: (bare + (entry.name.map { " " + $0 } ?? "")).lowercased())
        }
        var harnesses = on ?? []
        for model in models where !harnesses.contains(where: { $0.id == model.engine }) { harnesses.append(Harness(model.engine)) }
        if harnesses.isEmpty, on == nil { harnesses = [Harness(.pi)] }
        // pi first, as the rail lists it; the others keep their order.
        self.harnesses = harnesses.filter { $0.id == .pi } + harnesses.filter { $0.id != .pi }
    }

    /// This picker for a form holding `model`, which `readiness` says can't start (HarnessReadyMac): its harness is listed even when it is
    /// off or missing, with the model on its own row there and why. With nothing chosen and nothing to run, it lists nothing.
    public func keeping(_ model: String, readiness: NewThreadReadiness?) -> HarnessModelPicker {
        guard let readiness, let card = readiness.card else { return self }
        var picker = self
        picker.card = card
        guard readiness.keepsChoice else {
            picker.harnesses = []
            return picker
        }
        let engine = AgentEngine.parse(model).engine
        picker.kept = Entry(id: model)
        picker.keptNote = readiness.rowNote
        if !harnesses.contains(where: { $0.id == engine }) { picker.harnesses.append(Harness(engine)) }
        return picker
    }

    /// The card over `tab`'s list, or in place of the whole picker where nothing can be listed.
    public func card(on tab: Tab) -> NewThreadReadiness.Card? {
        guard let kept else { return card }
        return tab == .harness(AgentEngine.parse(kept.id).engine) ? card : nil
    }

    /// This picker less one harness and its models.
    public func withoutHarness(_ engine: AgentEngine) -> HarnessModelPicker {
        HarnessModelPicker(entries: models.filter { $0.engine != engine }.map(\.entry), on: harnesses.filter { $0.id != engine },
                           failed: failed.subtracting([engine]), museEmptyReason: museEmptyReason)
    }

    /// The listing's models with what their rows show (`ModelListing.contexts`, `serviceTiers`, `names`).
    public init(listing: ModelListing, on: [Harness]? = nil) {
        self.init(entries: Self.entries(listing), on: on ?? listing.pickerHarnesses, failed: listing.failedEngines, museEmptyReason: listing.museEmptyReason)
    }

    /// The listing's models as rows list them.
    public static func entries(_ listing: ModelListing) -> [Entry] {
        listing.models.map {
            Entry(id: $0, context: listing.contexts?[$0], fast: (listing.serviceTiers?[$0] ?? []).contains { $0 != ServiceTier.standard.rawValue },
                  name: listing.name(of: $0))
        }
    }

    /// What a thread's model change is given for a pick (`picked` as listed): a model of the thread's own harness as that harness
    /// names it, as ever; another harness's led by that harness's id, pi's too ("kestrel:openai/gpt-6.1", "pi:anthropic/claude-opus-5"),
    /// so the host switches the thread's harness with it.
    public static func threadModelChange(for picked: String, on harness: AgentEngine) -> String {
        let (engine, model) = AgentEngine.parse(picked)
        return engine == harness ? model : engine.rawValue + ":" + model
    }

    /// "Pi", "Kestrel"; another as its id, capitalized.
    public static func name(of engine: AgentEngine) -> String {
        if engine == .muse { return "Muse Code" }
        if engine == .antigravity { return "Antigravity" }
        if engine.rawValue == "claude" { return "Claude Code" }
        return engine == .pi ? "Pi" : engine.rawValue.prefix(1).uppercased() + engine.rawValue.dropFirst()
    }

    public func name(of engine: AgentEngine) -> String { harnesses.first { $0.id == engine }?.name ?? Self.name(of: engine) }

    /// Whether `engine` has a model to offer.
    public func offersModels(_ engine: AgentEngine) -> Bool { models.contains { $0.engine == engine } }

    /// Whether `engine` has no model to offer because its list couldn't be read: its page offers to try again, not to sign in.
    public func failedToLoad(_ engine: AgentEngine) -> Bool { failed.contains(engine) && !offersModels(engine) }

    /// Whether `engine`'s list couldn't be read while it still lists what it had: the list says so, with Try again.
    public func failedBeside(_ engine: AgentEngine) -> Bool { failed.contains(engine) && offersModels(engine) }

    /// Each word typed appears in the model's id (without its harness) or its name, ignoring case: ids join words with
    /// hyphens, people type spaces.
    private static func words(_ query: String) -> [String] { query.lowercased().split(separator: " ").map(String.init) }

    /// The provider a model belongs to in the picker: Antigravity namespaces every model under `google/`, so Claude
    /// and OpenAI models are grouped under their own makers rather than Google.
    private static func provider(of bare: String, on engine: AgentEngine, name: String?) -> String {
        let raw = NativeModelChoices.provider(bare)
        guard engine == .antigravity else { return raw }
        let model = bare.split(separator: "/", maxSplits: 1).dropFirst().first.map(String.init) ?? bare
        let probe = (model + " " + (name ?? "")).lowercased()
        if probe.contains("claude") { return "anthropic" }
        if probe.hasPrefix("gpt-") || probe.contains(" gpt-") || probe.contains("openai") { return "openai" }
        return raw
    }

    private static func matches(_ model: Model, _ words: [String]) -> Bool { words.allSatisfy { model.key.contains($0) } }

    /// Recent, then each harness; with a search, how many it finds in each.
    public func rail(query: String = "") -> [RailItem] {
        let words = Self.words(query)
        if harnesses.isEmpty, card != nil { return [] }
        return [RailItem(tab: .recent, title: "Recent", count: nil, signIn: false)] + harnesses.map { harness in
            let count = words.isEmpty ? nil : models.filter { $0.engine == harness.id && Self.matches($0, words) }.count
            // A qualified Muse launch can succeed without any catalog. Only account/read
            // saying loggedOut authorizes the sign-in prompt, never an empty model list.
            let signIn = harness.id == .muse ? museEmptyReason == .loggedOut : !failed.contains(harness.id)
            return RailItem(tab: .harness(harness.id), title: harness.name, count: count,
                            signIn: signIn && !offersModels(harness.id),
                            warning: kept.map { AgentEngine.parse($0.id).engine } == harness.id ? keptNote : nil)
        }
    }

    /// Where the picker opens: the current model's harness, else the first with a model.
    public func openingTab(current: String?) -> Tab {
        if let current, !current.isEmpty {
            let engine = AgentEngine.parse(current).engine
            if harnesses.contains(where: { $0.id == engine }) { return .harness(engine) }
        }
        guard let first = harnesses.first else { return .recent }
        return .harness(harnesses.first { offersModels($0.id) }?.id ?? first.id)
    }

    /// The rail's tabs: Recent and each harness.
    public var tabs: [Tab] { [.recent] + harnesses.map { .harness($0.id) } }

    /// What the list shows. A search covers every harness, its sections led by their harness where more than one is on; else a
    /// harness's models by provider, or the still-offered recent models, newest first with each row's source.
    public func sections(tab: Tab, query: String = "", recent: [String] = [], current: String?) -> [Section] {
        let words = Self.words(query)
        let named = harnesses.count > 1
        if !words.isEmpty {
            return group(models.filter { Self.matches($0, words) }, named: named, current: current)
        }
        switch tab {
        case .harness(let engine):
            return keptSection(engine) + group(models.filter { $0.engine == engine }, named: false, current: current)
        case .recent:
            let byID = Dictionary(models.map { ($0.entry.id, $0) }, uniquingKeysWith: { first, _ in first })
            var seen = Set<String>()
            let picked = recent.compactMap { id -> Model? in
                guard seen.insert(id).inserted, let model = byID[id] else { return nil }
                return model
            }
            // A recent row names its own source. Grouping by provider would move an older
            // pick ahead of a newer one whenever a provider appears twice.
            let rows = group(picked, named: true, current: current).flatMap { section in
                section.rows.map { row in (row.id, Section(id: row.id, title: section.title, rows: [row])) }
            }
            let byModel = Dictionary(uniqueKeysWithValues: rows)
            return picked.compactMap { byModel[$0.entry.id] }
        }
    }

    /// The form's model that can't run, checked, over what its harness does offer.
    private func keptSection(_ engine: AgentEngine) -> [Section] {
        guard let kept, let keptNote, AgentEngine.parse(kept.id).engine == engine else { return [] }
        let bare = AgentEngine.parse(kept.id).model
        let provider = NativeTurnError.providerName(Self.provider(of: bare, on: engine, name: nil))
        return [Section(id: "kept", title: provider, rows: [
            Row(id: kept.id, title: NewThreadRules.shortModel(bare), name: nil, context: keptNote, fast: false, isCurrent: true, unavailable: true),
        ])]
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
            func title(_ model: Model) -> String {
                NativeModelChoices.title(AgentEngine.parse(model.entry.id).model, name: model.entry.name)
            }
            var counts: [String: Int] = [:]
            for model in group { counts[title(model).lowercased(), default: 0] += 1 }
            return Section(id: key, title: titles[key] ?? key, rows: group.map { model in
                let bare = AgentEngine.parse(model.entry.id).model
                let shown = title(model)
                let shared = (counts[shown.lowercased()] ?? 0) > 1
                return Row(id: model.entry.id, title: shared ? bare : shown, name: shared ? nil : model.entry.name,
                           context: model.entry.context, fast: model.entry.fast, isCurrent: model.entry.id == current)
            })
        }
    }

    /// What an empty harness's page says (PickerMacEmpty): the title, and how its models come.
    public static func emptyTitle(_ name: String) -> String { "Nothing signed in for \(name)" }

    public func emptyWords(_ engine: AgentEngine) -> (title: String, message: String) {
        let name = name(of: engine)
        if engine == .muse {
            switch museEmptyReason {
            case .rejected: return ("Meta rejected the credential", "Check your Meta sign-in or API key in Settings.")
            case nil: return ("No Muse Code models available", "Reopen the picker to check again.")
            case .loggedOut: break
            }
        }
        return (Self.emptyTitle(name), Self.emptyMessage(engine, name: name))
    }

    public static func emptyMessage(_ engine: AgentEngine, name: String) -> String {
        if engine == .muse { return "Sign in with Meta to use your Muse Code plan, or add an API key." }
        if engine == .codex { return "Sign in with ChatGPT to use your plan, or add an OpenAI API key." }
        return "Sign in to use \(name) models here."
    }

    /// What it says instead where the list couldn't be read (`failedToLoad`), and its action.
    public static let failedMessage = "Couldn't load models"
    public static let retryTitle = "Try again"

    /// The empty page's action, and the list's last row.
    public static func settingsTitle(_ name: String) -> String { "Open Settings ▸ \(name)" }
    public static let signInRow = "Sign in to another provider…"
}

extension ModelListing {
    public var pickerHarnesses: [HarnessModelPicker.Harness]? {
        enabledHarnesses?.map { HarnessModelPicker.Harness(AgentEngine(rawValue: $0)) }
    }

    /// `failedHarnesses` as engines.
    public var failedEngines: Set<AgentEngine> { Set((failedHarnesses ?? []).map { AgentEngine(rawValue: $0) }) }

    /// Whether a harness that is on came with no models: signed out, or the host's ask of it failed. A client asks
    /// again rather than keep such a listing.
    public var isMissingAHarness: Bool {
        guard let enabledHarnesses else { return false }
        let listed = Set((newThreadModels ?? []).map { AgentEngine.parse($0).engine })
        return enabledHarnesses.contains { !listed.contains(AgentEngine(rawValue: $0)) }
    }

    /// A running thread can name a model the host couldn't list. Keep it selected
    /// without treating it as a successful catalog read or adding it to new threads.
    public func forRunningThread(current: String?) -> ModelListing {
        var listing = everyHarness
        guard let current, current.hasPrefix("muse:meta/"), current != "muse:meta/",
              enabledHarnesses?.contains(AgentEngine.muse.rawValue) == true,
              museEmptyReason == nil || failedEngines.contains(.muse),
              !listing.models.contains(current) else { return listing }
        listing.models.insert(current, at: 0)
        return listing
    }

    /// The unrestricted pi catalog is still available to pi-specific callers. A thread picker
    /// must not add its models back when the host turned pi off.
    public var everyHarness: ModelListing { forNewThreads }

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
        listing.names = keyed(names).flatMap { $0.isEmpty ? nil : $0 }
        listing.withoutImages = withoutImages.map { blind in listed.filter(blind.contains).map(bare) }
        return listing
    }
}
