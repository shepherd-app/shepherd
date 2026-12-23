import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import UIKit

// The sidebar's comings and goings over the overview and a thread (DuoOpenOverview, DuoOpenThread, DuoOpenSidePane, iPadSidebar): what the
// window shows once the sidebar is pressed away and back, by the system's Show sidebar and by the card's own. Nothing is left behind
// the card, and no second button is drawn. Run them posed (`run-simulator.sh -f open`) or on an iPad.
extension FixtureCatalog {
    static var chrome: [FixtureScreen] {
        let fleet = HomeFixtureData.fleet()
        let settle: @MainActor (MobileApp) async -> Void = { app in await HomeFeed.of(app.hosts).refresh() }
        return [
            // The sidebar away, the overview alone.
            FixtureScreen(name: "chrome-overview-away", hosts: fleet, prepare: { app in
                await settle(app)
                await OverviewOpenCheck.hideSidebar(app)
            }),
            // The sidebar brought back by the card's own binding over the overview.
            FixtureScreen(name: "chrome-overview-back", hosts: fleet, prepare: { app in
                await settle(app)
                await OverviewOpenCheck.hideSidebar(app)
                app.navigator.padColumns = .all
                try? await Task.sleep(for: .seconds(2))
            }),
            // The system's Show sidebar pressed, as a finger does.
            FixtureScreen(name: "chrome-overview-system", hosts: fleet, prepare: { app in
                await settle(app)
                SidebarAutomationsCheck.enableAccessibility()
                await OverviewOpenCheck.hideSidebar(app)
                try? await Task.sleep(for: .seconds(1))
                if let toggle = SidebarAutomationsCheck.all.first(where: { $0.accessibilityLabel?.lowercased().contains("sidebar") == true }) {
                    FixtureCheck.report("FIXTURE CHECK ok: pressing \(toggle.accessibilityLabel ?? "") -> \(toggle.accessibilityActivate())")
                } else {
                    FixtureCheck.report("FIXTURE CHECK FAILED: no sidebar button among \(SidebarAutomationsCheck.labels())")
                }
                try? await Task.sleep(for: .seconds(2))
            }),
            // The sidebar over a thread: VoiceOver reads the sidebar alone, and its escape puts it away. Run it on an iPad upright
            // and in landscape (docked), and on the Duo's inner display held wide (`-f open`), where an open side pane sends the
            // docked sidebar over the thread.
            FixtureScreen(name: "chrome-sidebar-covers", hosts: ReviewFixture.hosts(),
                          routes: [.thread(FixtureData.ref(FixtureData.preview))], prepare: SidebarCoverCheck.run),
        ]
    }
}

@MainActor enum SidebarCoverCheck {
    private static let hide = "Hide sidebar"
    private static let composer: Set = ["Attach images", "Attach and commands"]
    private static let pane = "Side pane"
    /// What the covered screen says of itself: its composer, its side pane, and its bar's side-pane button.
    private static let detail = composer.union([pane, "Show side pane", "Hide side pane"])

    static func run(_ app: MobileApp) async {
        let navigator = app.navigator
        guard navigator.layout == .pad else {
            return FixtureCheck.report("FIXTURE CHECK ok: no sidebar covers a thread on this layout")
        }
        SidebarAutomationsCheck.enableAccessibility()
        // The hinge and the window's shape are reported after the first frame.
        try? await Task.sleep(for: .seconds(2))
        if !navigator.padSidebarOverlays {
            navigator.padColumns = .all
            func bothAreRead() -> Bool {
                let read = SpokenTree.labels()
                return read.contains(hide) && !read.isDisjoint(with: composer)
            }
            await FixtureCheck.wait("the docked sidebar and the thread beside it to be read", seconds: 15) { bothAreRead() }
            FixtureCheck.check(bothAreRead(), "a docked sidebar and the thread beside it are both read")
            guard navigator.hingeClosed != nil else { return }
            navigator.sidePane.isOpen = true
            FixtureCheck.check(navigator.padSidebarOverlays, "the open side pane leaves the sidebar no room beside the thread")
        }
        await covered(navigator)
    }

    private static func covered(_ navigator: MobileNavigator) async {
        let paneOpen = navigator.sidePane.isOpen
        func detailIsRead() -> Bool {
            let read = SpokenTree.labels()
            return !read.contains(hide) && !read.isDisjoint(with: composer) && (!paneOpen || read.contains(pane))
        }
        // First that the walk reaches the detail at all, or finding nothing under the sidebar would say nothing.
        navigator.padColumns = .detailOnly
        await FixtureCheck.wait("the uncovered thread to be read", seconds: 15) { detailIsRead() }
        FixtureCheck.check(detailIsRead(), "with the sidebar away the thread is read\(paneOpen ? ", and its side pane" : "")")

        navigator.padColumns = .all
        await FixtureCheck.wait("the sidebar to be read", seconds: 15) { SpokenTree.labels().contains(hide) }
        try? await Task.sleep(for: .seconds(1))
        let left = SpokenTree.labels().intersection(detail)
        FixtureCheck.check(left.isEmpty, "nothing under the sidebar is read (\(left.sorted()))")

        // VoiceOver offers an escape to the element it is on, then to what holds it.
        let button = SpokenTree.all.first { $0.object.accessibilityLabel == hide }
        let holders: [NSObject] = button.map { [$0.object] + Array($0.path.reversed()) } ?? []
        FixtureCheck.check(holders.contains { $0.accessibilityPerformEscape() }, "the sidebar takes an escape")
        await FixtureCheck.wait("the thread to be read again after the escape", seconds: 15) { detailIsRead() }
        FixtureCheck.check(navigator.padColumns == .detailOnly && detailIsRead(), "escape puts the sidebar away and the thread is read again")
    }
}

/// The accessibility tree as VoiceOver walks it: a view's own list of elements stands for its subviews, and what is hidden, or beside
/// something modal, is left out. (`SidebarAutomationsCheck.all` collects every element any path reaches, hidden ones too.)
@MainActor enum SpokenTree {
    struct Element {
        let object: NSObject
        /// What holds it, outermost first.
        let path: [NSObject]
    }

    /// Every element and container, in order.
    static var all: [Element] {
        var found: [Element] = []
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for window in scene.windows { visit(window, path: [], into: &found) }
        }
        return found
    }

    static func labels() -> Set<String> { Set(all.compactMap { $0.object.accessibilityLabel }) }

    private static func visit(_ object: NSObject, path: [NSObject], into found: inout [Element]) {
        guard path.count < 80, !object.accessibilityElementsHidden else { return }
        if let view = object as? UIView, view.isHidden || view.alpha < 0.01 { return }
        found.append(Element(object: object, path: path))
        guard !object.isAccessibilityElement else { return }
        let held = children(of: object)
        let modal = held.filter { $0.accessibilityViewIsModal }
        for child in modal.isEmpty ? held : modal { visit(child, path: path + [object], into: &found) }
    }

    private static func children(of object: NSObject) -> [NSObject] {
        if let list = object.accessibilityElements { return list.compactMap { $0 as? NSObject } }
        let count = object.accessibilityElementCount()
        if count != NSNotFound, count > 0 {
            return (0..<count).compactMap { object.accessibilityElement(at: $0) as? NSObject }
        }
        guard let view = object as? UIView else { return [] }
        return view.subviews
    }
}
