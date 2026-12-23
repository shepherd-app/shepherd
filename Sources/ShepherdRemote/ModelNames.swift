import Foundation
import Observation
import ShepherdCore
import ShepherdProtocol

/// What harnesses call their models ("Claude Opus 4.6"), as listings said (`ModelListing.names`), for a surface that holds
/// only an id: a saved default, a run's model, a search preview. A value, so pure presentation can take it.
public struct ModelNameLookup: Equatable, Sendable {
    public static let none = ModelNameLookup()

    /// By the id as listed: pi's bare ("anthropic/claude-opus-4-6"), another harness's led by its id.
    private var listed: [String: String] = [:]
    /// By the id without its harness, for an id saved without one (a Kestrel thread's model is "openai/gpt-6").
    private var bare: [String: String] = [:]

    public init(_ listings: [ModelListing] = []) {
        for listing in listings { learn(listing) }
    }

    public mutating func learn(_ listing: ModelListing) {
        for (id, name) in listing.names ?? [:] {
            listed[id] = name
            let model = AgentEngine.parse(id)
            // pi's own name wins for a bare id that several harnesses list.
            if model.engine == .pi || bare[model.model] == nil { bare[model.model] = name }
        }
    }

    /// The name `model`'s harness gives it, as listed or saved without its harness; nil where no listing named it.
    public func name(of model: String) -> String? {
        listed[model] ?? bare[AgentEngine.parse(model).model]
    }

    /// `model` as a row or chip reads it (`NativeModelChoices.title`).
    public func title(_ model: String) -> String { NativeModelChoices.title(AgentEngine.parse(model).model, name: name(of: model)) }
}

/// The names every listing this client read gave (`RemoteHostClient.listModels`, the Mac's own catalog). A view that reads one
/// redraws when a listing names its model.
@MainActor @Observable
public final class ModelNames {
    public static let shared = ModelNames()

    public private(set) var lookup = ModelNameLookup()

    public init() {}

    public func learn(_ listing: ModelListing) {
        guard listing.names?.isEmpty == false else { return }
        var next = lookup
        next.learn(listing)
        // Assigning an unchanged value would still redraw every view that reads a name.
        if next != lookup { lookup = next }
    }

    public func name(of model: String) -> String? { lookup.name(of: model) }

    public func title(_ model: String) -> String { lookup.title(model) }
}
