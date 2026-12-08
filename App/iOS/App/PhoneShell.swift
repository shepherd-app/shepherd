import SwiftUI
import ShepherdUI

/// iPhone, and iPhone Duo closed (DuoClosedHome board): five tabs, each its own stack. Home is
/// the inbox; Designs, Projects and Automations are their lists; Settings holds what More did
/// (hosts, design systems, extensions). Everything else is pushed through
/// `MobileNavigator.open`, which selects the route's tab first.
struct PhoneShell: View {
    @Environment(MobileNavigator.self) private var navigator
    @Environment(MobileHosts.self) private var hosts

    /// Home's badge in lantern, as the boards draw it (the system's red otherwise): SwiftUI has no tint for a tab's badge, so the
    /// tab bar's own appearance carries it, its background left to the system.
    init() {
        let badge = UITabBarItemAppearance()
        badge.normal.badgeBackgroundColor = UIColor(Color.sh.lantern)
        badge.normal.badgeTextAttributes = [.foregroundColor: UIColor(Color.sh.textOnPrimary)]
        let appearance = UITabBarAppearance()
        appearance.stackedLayoutAppearance = badge
        appearance.inlineLayoutAppearance = badge
        appearance.compactInlineLayoutAppearance = badge
        UITabBar.appearance().standardAppearance = appearance
        UITabBar.appearance().scrollEdgeAppearance = appearance
    }

    var body: some View {
        @Bindable var navigator = navigator
        // Home's badge is the Needs you count (lantern: see `init`).
        let needsYou = SidebarThreads.of(hosts).groups(HomeFeed.of(hosts).model).needsYou.count
        let loops = AutomationsStore.of(hosts).loopsShown
        TabView(selection: $navigator.tab) {
            Tab("Home", systemImage: "house", value: MobileNavigator.Tab.home) {
                NavigationStack(path: $navigator.homePath) {
                    HomeScreen().modifier(DuoClosedColumn()).mobileDestinations()
                }
            }
            .badge(needsYou)
            Tab("Designs", systemImage: "pencil.tip", value: MobileNavigator.Tab.designs) {
                NavigationStack(path: $navigator.designsPath) {
                    DesignsScreen().modifier(DuoClosedColumn()).mobileDestinations()
                }
            }
            Tab("Projects", systemImage: "square.stack.3d.up", value: MobileNavigator.Tab.projects) {
                NavigationStack(path: $navigator.projectsPath) {
                    ProjectsScreen().modifier(DuoClosedColumn()).mobileDestinations()
                }
            }
            // Settings ▸ Experiments ▸ Loops on a connected host: the tab is Loops. Two fixed tabs rather than one whose
            // symbol follows the setting (DesignRules › symbol-rename-under-animation); both keep the same stack.
            if loops {
                Tab("Loops", systemImage: SHGlyph.loops.symbolName, value: MobileNavigator.Tab.automations) {
                    automationsStack
                }
            } else {
                Tab("Automations", systemImage: SHGlyph.automation.symbolName, value: MobileNavigator.Tab.automations) {
                    automationsStack
                }
            }
            Tab("Settings", systemImage: "gearshape", value: MobileNavigator.Tab.settings) {
                NavigationStack(path: $navigator.settingsPath) {
                    SettingsScreen().modifier(DuoClosedColumn()).mobileDestinations()
                }
            }
        }
    }

    private var automationsStack: some View {
        @Bindable var navigator = navigator
        return NavigationStack(path: $navigator.automationsPath) {
            AutomationsScreen().modifier(DuoClosedColumn()).mobileDestinations()
        }
    }
}
