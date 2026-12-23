import SwiftUI
import ShepherdCore
import ShepherdRemote

struct AutomationsDestination: View {
    let route: AutomationsRoute

    var body: some View {
        switch route {
        case .detail(let host, let automation):
            AutomationDetailScreen(key: AutomationKey(host: host, automation: automation))
        case .edit(let host, let automation):
            AutomationEditorScreen(host: host, automation: automation)
        case .pick(let host, let automation):
            LoopPickScreen(key: AutomationKey(host: host, automation: automation))
        case .journal(let host, let automation):
            LoopJournalScreen(key: AutomationKey(host: host, automation: automation))
        }
    }
}

/// How the other screens reach automations.
@MainActor
enum AutomationsHooks {
    /// Opens one automation: pushed on iPhone; on iPad the list opens with it selected.
    static func open(_ key: AutomationKey, navigator: MobileNavigator) {
        switch navigator.layout {
        case .phone:
            navigator.open(.automations(.detail(host: key.host, automation: key.automation)))
        case .pad:
            navigator.loopWindow.chosen = key
            navigator.open(.home(.automations))
        }
    }

    /// The form for a new automation.
    static func create(host: UUID? = nil, navigator: MobileNavigator) {
        navigator.present(.automations(.edit(host: host, automation: nil)))
    }

    /// A Goal loop's waiting Pick (a pick notification, the sidebar's Needs you): the loop opens,
    /// and its pick sheet over it.
    static func openPick(_ key: AutomationKey, navigator: MobileNavigator) {
        open(key, navigator: navigator)
        navigator.present(.automations(.pick(host: key.host, automation: key.automation)))
    }
}

extension MobileRoute {
    /// A screen under Loops (a loop's detail or journal), for the sidebar's row.
    var isAutomations: Bool {
        if case .automations = self { return true }
        return false
    }
}

extension MobileNavigator {
    /// Closes `route` when it is the screen on top of the current stack, leaving the ones under it.
    func close(_ route: MobileRoute) {
        switch layout {
        case .phone:
            if self[path: tab].last == route { self[path: tab].removeLast() }
        case .pad:
            if padPath.last == route { padPath.removeLast() }
        }
    }
}
