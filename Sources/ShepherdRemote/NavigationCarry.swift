import Foundation

/// Navigation decisions for the compact and regular shells. The caller applies them to the
/// window, including presenting the pane and logging the palette's dismissal.
public enum NavigationCarry {
    /// Carry the active compact stack to regular width, before taking any pane screens.
    public static func widen(tab: MobileTab, path: [MobileRoute]) -> (selection: AgentRef?, path: [MobileRoute]) {
        if let root = tab.padRoot { return (nil, [root] + path) }
        if case .thread(let ref)? = path.first { return (ref, Array(path.dropFirst())) }
        return (nil, path)
    }

    /// Move only the top run of pane screens belonging to the thread beneath them. The top
    /// route carries details such as the file or run to reveal in the side pane.
    public static func takePaneScreens(selection: AgentRef?, path: [MobileRoute])
        -> (path: [MobileRoute], route: MobileRoute, tab: PadSidePaneTab)? {
        let pushed = path.lastIndex { if case .thread = $0 { true } else { false } }
        let thread: AgentRef? = if let pushed, case .thread(let ref) = path[pushed] { ref } else { selection }
        guard let thread else { return nil }
        let tabs = path.indices.map { index in
            index > (pushed ?? -1) && path[index].thread == thread ? path[index].sidePaneTab : nil
        }
        guard let (keep, tab) = PadSplitLayout.unfold(tabs), let top = path.last else { return nil }
        return (Array(path.prefix(keep)), top, tab)
    }

    /// The last screen owned by a tab picks the compact stack. Home keeps the screens under
    /// it; other tabs start at their last owned screen, omitting any tab root.
    /// `orchestrator`: the host whose conversation is the detail's root.
    ///
    /// `detail` is what the list on top showed beside it, which regular width never pushed: it is pushed over that list here,
    /// and only there.
    public static func narrow(selection: AgentRef?, orchestrator: UUID? = nil, path: [MobileRoute], presented: MobileRoute?,
                              detail: [MobileRoute] = [])
        -> (tab: MobileTab, path: [MobileRoute], search: MobileRoute?) {
        var stack = (selection.map { [MobileRoute.thread($0)] } ?? orchestrator.map { [.projects(.orchestrator(host: $0))] } ?? []) + path
        if let root = detail.first.flatMap(listRoot(of:)), path.last == root { stack += detail }
        let search: MobileRoute? = switch presented {
        case .search(.palette(let query))?, .search(.goTo(let query))?: .search(.search(query: query))
        default: nil
        }
        if var start = stack.lastIndex(where: { MobileTab.owner(of: $0) != nil }), let owner = MobileTab.owner(of: stack[start]) {
            // Its work and records are read over the conversation, which goes with them.
            if stack[start].isOrchestrator {
                start = stack.lastIndex { if case .projects(.orchestrator) = $0 { true } else { false } } ?? start
            }
            return (owner, owner == .home ? stack : Array(stack[start...].drop(while: \.isTabRoot)), search)
        }
        return (.home, stack, search)
    }

    /// The list that regular width shows `route` beside; nil for a screen it only ever pushes.
    private static func listRoot(of route: MobileRoute) -> MobileRoute? {
        switch route {
        case .forge(.pullRequest), .forge(.issue): .forge(.list)
        case .automations(.detail): .home(.automations)
        case .settings(let page) where page != .root: .settings(.root)
        default: nil
        }
    }

    /// An Orchestrator's conversation carried from a compact window: on iPad it is the detail's root, with what was over it pushed.
    public static func takeOrchestrator(path: [MobileRoute]) -> (host: UUID, path: [MobileRoute])? {
        for (index, route) in path.enumerated() {
            if case .projects(.orchestrator(let host)) = route { return (host, Array(path[(index + 1)...])) }
        }
        return nil
    }

    /// The stack over an Orchestrator's conversation. `beside`: its work has room next to it, so nothing of it is pushed; else the
    /// inspected assignment's record is, over Work or over the chat, whichever opened it.
    public static func drillIn(_ path: [MobileRoute], host: UUID, beside: Bool, inspecting: Bool) -> [MobileRoute] {
        let work = MobileRoute.projects(.orchestratorWork(host: host)), record = MobileRoute.projects(.orchestratorRecord(host: host))
        if beside { return path.filter { $0 != work && $0 != record } }
        guard inspecting else { return path.filter { $0 != record } }
        return path.contains(record) ? path : path + [record]
    }

    public static func removing(host: UUID, from path: [MobileRoute]) -> [MobileRoute] {
        path.filter { $0.host != host }
    }
}
