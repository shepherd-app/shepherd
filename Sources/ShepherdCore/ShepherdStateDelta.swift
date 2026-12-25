import Foundation

/// What changed between two workspaces a host sent one client, so a push of one agent's status is that agent and not the
/// whole workspace. `applied(to:)` on the older one gives exactly the newer one.
///
/// Every stored property of `ShepherdState` has one here, absent when it did not change (`ShepherdStateDeltaTests` fails
/// for a property this forgets). A list's changed elements travel whole.
public struct ShepherdStateDelta: Codable, Hashable, Sendable {
    /// What changed in a list whose elements have unique ids, as `ShepherdState.validate` makes sure.
    public struct List<Element: Codable & Hashable & Sendable & Identifiable>: Codable, Hashable, Sendable
    where Element.ID: Codable & Sendable {
        /// The changed elements, each put where the one with its id was, and the new ones, added at the end.
        public var set: [Element]?
        public var removed: [Element.ID]?
        /// Every id in the new order, only when `removed` and `set` alone leave another one.
        public var order: [Element.ID]?

        /// Nil when the lists are equal.
        init?(from old: [Element], to new: [Element]) {
            // Lists that share storage, as an untouched one does, compare without reading an element.
            guard old != new else { return nil }
            var set: [Element] = []
            if old.count <= new.count, zip(old, new).allSatisfy({ $0.id == $1.id }) {
                for (before, after) in zip(old, new) where before != after { set.append(after) }
                set += new[old.count...]
            } else {
                let before = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
                let kept = Set(new.map(\.id))
                set = new.filter { before[$0.id] != $0 }
                let removed = old.map(\.id).filter { !kept.contains($0) }
                if !removed.isEmpty { self.removed = removed }
                let order = new.map(\.id)
                let left = old.map(\.id).filter(kept.contains) + set.map(\.id).filter { before[$0] == nil }
                if left != order { self.order = order }
            }
            if !set.isEmpty { self.set = set }
        }

        func applied(to old: [Element]) throws -> [Element] {
            var list = old
            if let removed {
                let gone = Set(removed)
                list.removeAll { gone.contains($0.id) }
                guard list.count == old.count - gone.count else { throw Mismatch() }
            }
            if let set {
                var index = Dictionary(list.indices.map { (list[$0].id, $0) }, uniquingKeysWith: { $1 })
                for element in set {
                    if let at = index[element.id] {
                        list[at] = element
                    } else {
                        index[element.id] = list.count
                        list.append(element)
                    }
                }
            }
            if let order {
                let elements = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
                guard order.count == list.count else { throw Mismatch() }
                list = try order.map { id in
                    guard let element = elements[id] else { throw Mismatch() }
                    return element
                }
            }
            return list
        }
    }

    /// A property replaced whole; `value` is nil when it became nil.
    public struct Replacement<Value: Codable & Hashable & Sendable>: Codable, Hashable, Sendable {
        public var value: Value?

        /// Nil when they are equal.
        init?(from old: Value?, to new: Value?) {
            guard old != new else { return nil }
            value = new
        }
    }

    /// The delta was made from another workspace than the one it was applied to.
    public struct Mismatch: Error {}

    public var spaces: List<Space>?
    public var tabs: List<Tab>?
    public var agents: List<Agent>?
    public var automations: List<Automation>?
    public var designs: List<Design>?
    public var projects: List<Project>?
    public var projectSummaries: Replacement<[LogicalProjectSummary]>?
    public var projectExecutions: Replacement<[ProjectExecutionReceipt]>?
    public var sidebarIcons: Replacement<[String: Data]>?
    public var sidebarIconRevision: Replacement<UUID>?
    public var chosenSpaceIcons: Replacement<Set<String>>?

    public init(from old: ShepherdState, to new: ShepherdState) {
        spaces = List(from: old.spaces, to: new.spaces)
        tabs = List(from: old.tabs, to: new.tabs)
        agents = List(from: old.agents, to: new.agents)
        automations = List(from: old.automations, to: new.automations)
        designs = List(from: old.designs, to: new.designs)
        projects = List(from: old.projects, to: new.projects)
        projectSummaries = Replacement(from: old.projectSummaries, to: new.projectSummaries)
        projectExecutions = Replacement(from: old.projectExecutions, to: new.projectExecutions)
        sidebarIcons = Replacement(from: old.sidebarIcons, to: new.sidebarIcons)
        sidebarIconRevision = Replacement(from: old.sidebarIconRevision, to: new.sidebarIconRevision)
        chosenSpaceIcons = Replacement(from: old.chosenSpaceIcons, to: new.chosenSpaceIcons)
    }

    /// `old` with the changes made. Throws `Mismatch` when it can't be the workspace the delta was made from.
    public func applied(to old: ShepherdState) throws -> ShepherdState {
        var state = old
        if let spaces { state.spaces = try spaces.applied(to: old.spaces) }
        if let tabs { state.tabs = try tabs.applied(to: old.tabs) }
        if let agents { state.agents = try agents.applied(to: old.agents) }
        if let automations { state.automations = try automations.applied(to: old.automations) }
        if let designs { state.designs = try designs.applied(to: old.designs) }
        if let projects { state.projects = try projects.applied(to: old.projects) }
        if let projectSummaries { state.projectSummaries = projectSummaries.value }
        if let projectExecutions { state.projectExecutions = projectExecutions.value ?? [] }
        if let sidebarIcons { state.sidebarIcons = sidebarIcons.value }
        if let sidebarIconRevision { state.sidebarIconRevision = sidebarIconRevision.value }
        if let chosenSpaceIcons { state.chosenSpaceIcons = chosenSpaceIcons.value }
        return state
    }
}
