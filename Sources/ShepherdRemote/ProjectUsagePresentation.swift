import Foundation
import ShepherdCore

/// A Project's Usage tab (Mac pane, iPhone and iPad screen): the total, each model's part, and each thread's share, largest first,
/// with the helpers it started under it. Words only; the views draw them.
public struct ProjectUsagePresentation: Equatable, Sendable {
    public struct Line: Equatable, Sendable, Identifiable {
        public var id: String
        /// A helper's line sits under its thread's.
        public var isHelper: Bool
        public var title: String
        /// "Resolved · 2 helpers · $1.20", "Runs on another Mac, not counted".
        public var detail: String?
        /// "7.5M"
        public var tokens: String
        /// "62%"
        public var share: String
        /// The task whose thread the line opens; nil for the coordinator (the page itself) and for tasks the Project no longer lists.
        public var taskID: ProjectTaskID?
    }

    /// "7.5M tokens"
    public var total: String
    /// "2.1M in · 40K out · 5.3M cached · $3.20"
    public var detail: String
    public var models: [Line]
    public var threads: [Line]

    /// `listed`: the tasks the Project page can open.
    /// `names` name each model as its harness does (`ModelNames`); a model no listing named keeps its id.
    public init(_ usage: ProjectUsage, listed: Set<ProjectTaskID>, names: ModelNameLookup = .none) {
        total = "\(Self.tokens(usage.tokens.total)) tokens"
        let cached = usage.tokens.cacheRead + usage.tokens.cacheWrite
        detail = ["\(Self.tokens(usage.tokens.input)) in", "\(Self.tokens(usage.tokens.output)) out",
                  cached > 0 ? "\(Self.tokens(cached)) cached" : nil, Self.cost(usage.tokens.cost)]
            .compactMap { $0 }.joined(separator: " · ")
        func share(_ tokens: ProjectUsage.Tokens) -> String {
            usage.tokens.total > 0 ? (Double(tokens.total) / Double(usage.tokens.total)).formatted(.percent.precision(.fractionLength(0))) : "0%"
        }
        models = usage.models.map { .init(id: $0.model, isHelper: false, title: names.name(of: $0.model) ?? $0.model, detail: Self.cost($0.tokens.cost),
                                          tokens: Self.tokens($0.tokens.total), share: share($0.tokens)) }
        threads = usage.threads.flatMap { thread -> [Line] in
            let link = thread.taskID.flatMap { listed.contains($0) ? $0 : nil }
            let status: String? = switch (thread.role, thread.phase) {
            case (.coordinator, _): nil
            case (_, .resolved?): "Resolved"
            case (_, .running?), (_, .reserved?): "Working"
            case (_, .waiting?): "Waiting on you"
            case (_, .failed?): "Failed"
            default: nil
            }
            let helpers = thread.helpers.count
            let detail = thread.unavailable ? "Runs on another Mac, not counted"
                : [status, helpers > 0 ? (helpers == 1 ? "1 helper" : "\(helpers) helpers") : nil, Self.cost(thread.tokens.cost)]
                    .compactMap { $0 }.joined(separator: " · ")
            return [Line(id: thread.id.rawValue, isHelper: false, title: thread.title, detail: detail.isEmpty ? nil : detail,
                         tokens: thread.unavailable ? "–" : Self.tokens(thread.tokens.total), share: share(thread.tokens), taskID: link)]
                + thread.helpers.map { Line(id: "\(thread.id.rawValue)/\($0.id)", isHelper: true, title: $0.name, detail: Self.cost($0.tokens.cost),
                                            tokens: Self.tokens($0.tokens.total), share: share($0.tokens), taskID: link) }
        }
    }

    /// "7.52M", "40K", "812".
    public static func tokens(_ count: Int) -> String {
        count.formatted(.number.notation(.compactName).precision(.significantDigits(1...3)))
    }

    /// "$3.20"; nil when the provider priced nothing.
    static func cost(_ dollars: Double) -> String? {
        dollars >= 0.005 ? dollars.formatted(.currency(code: "USD")) : nil
    }
}
