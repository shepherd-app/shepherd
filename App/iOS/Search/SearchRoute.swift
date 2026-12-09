import SwiftUI
import ShepherdUI
import ShepherdRemote

/// Where other screens open search (Home's search button, the iPad sidebar, ⌘K): the palette
/// on iPad, the search screen on iPhone.
@MainActor
enum SearchHooks {
    static func open(query: String = "", goTo: Bool = false, navigator: MobileNavigator) {
        switch navigator.layout {
        case .pad: navigator.present(.search(goTo ? .goTo(query: query) : .palette(query: query)))
        case .phone: navigator.open(.search(.search(query: query)))
        }
    }

    /// ⌘K (⌘P for Go to): opens search, switches the palette to the other scope, or closes it when
    /// it already shows that one. Another sheet (a new thread's draft, a delete in progress) is
    /// never replaced by it.
    static func toggle(goTo: Bool = false, navigator: MobileNavigator) {
        switch navigator.presented?.route {
        case .search(.palette)?: goTo ? open(goTo: true, navigator: navigator) : navigator.dismissPresented()
        case .search(.goTo)?: goTo ? navigator.dismissPresented() : open(navigator: navigator)
        case nil: open(goTo: goTo, navigator: navigator)
        default: break
        }
    }
}

struct SearchDestination: View {
    let route: SearchRoute

    var body: some View {
        switch route {
        case .search(let query): MobileSearchScreen(initialQuery: query)
        case .palette(let query): SearchPalette(initialQuery: query)
        case .goTo(let query): SearchPalette(initialQuery: query, goTo: true)
        case .rename(let ref): RenameAgentSheet(ref: ref)
        case .moveToMac(let ref): MoveToMacSheet(ref: ref)
        case .delete(let ref): DeleteAgentSheet(ref: ref)
        case .nameGroup(let threads, let group): NameGroupSheet(threads: threads, group: group)
        case .problem(let title, let message): ActionProblemSheet(title: title, message: message)
        }
    }
}

/// ⌘K and ⌘P, in the menu bar and the keyboard shortcuts overlay (the app's scene adds it), for the
/// focused window's navigator; nil (no window focused) disables it.
struct SearchCommands: Commands {
    let navigator: MobileNavigator?

    var body: some Commands {
        CommandGroup(after: .textEditing) {
            Button("Search Threads…") {
                if let navigator { SearchHooks.toggle(navigator: navigator) }
            }
            .keyboardShortcut(MobileShortcut.search.shortcut)
            .disabled(navigator == nil)
            Button("Go to…") {
                if let navigator { SearchHooks.toggle(goTo: true, navigator: navigator) }
            }
            .keyboardShortcut(MobileShortcut.goTo.shortcut)
            .disabled(navigator == nil)
        }
    }
}
