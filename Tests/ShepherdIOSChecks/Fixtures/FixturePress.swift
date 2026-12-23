import Foundation
import UIKit
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// Presses a control through accessibility once the screen has settled, and waits for what it does.
@MainActor
enum FixturePress {
    /// The visible navigation bar's system Back, asked the way VoiceOver's escape gesture asks it: the real pop, with the same
    /// interactive-transition bookkeeping, and no dependence on how this OS names or exposes the back button.
    private static func escapeVisibleBar() -> Bool {
        func bars(in view: UIView, into found: inout [UINavigationBar]) {
            if let bar = view as? UINavigationBar { found.append(bar) }
            for sub in view.subviews { bars(in: sub, into: &found) }
        }
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for window in scene.windows where !window.isHidden {
                var found: [UINavigationBar] = []
                bars(in: window, into: &found)
                for bar in found where !bar.isHidden && bar.alpha > 0 && bar.backItem != nil
                    && bar.convert(bar.bounds, to: nil).intersects(window.bounds) {
                    let nav = bar.delegate as? UINavigationController
                    if let nav, nav.viewControllers.count < 2 || nav.transitionCoordinator != nil { continue }
                    if bar.accessibilityPerformEscape() { return true }
                    if let nav, nav.accessibilityPerformEscape() { return true }
                }
            }
        }
        return false
    }

    /// Presses the first activatable control with this label. The toolbar, a back button and a heading can share one.
    @discardableResult
    private static func activate(_ label: String, prefix: Bool, goingBack: Bool) -> Bool {
        if goingBack, escapeVisibleBar() { return true }
        let matches = SidebarAutomationsCheck.all.filter { element in
            guard let text = element.accessibilityLabel else { return false }
            return prefix ? text.hasPrefix(label) : text == label
        }
            .filter { $0.accessibilityTraits.contains(.button) && !$0.accessibilityTraits.contains(.selected)
                && !$0.accessibilityFrame.isEmpty && !$0.accessibilityTraits.contains(.notEnabled) }
            .sorted { $0.accessibilityFrame.minY < $1.accessibilityFrame.minY }
        for item in matches {
            if let button = item as? UIControl, button.isEnabled, button.allControlEvents.contains(.touchUpInside) {
                button.sendActions(for: .touchUpInside)
                return true
            }
            if item.accessibilityActivate() { return true }
            if let button = item as? UIControl, button.isEnabled, button.allControlEvents.contains(.primaryActionTriggered) {
                button.sendActions(for: .primaryActionTriggered)
                return true
            }
        }
        return false
    }

    /// No push, pop or sheet is still animating: a control pressed before that reports success and does nothing.
    private static func transitionsSettled() -> Bool {
        @MainActor func settled(_ controller: UIViewController) -> Bool {
            controller.transitionCoordinator == nil && controller.children.allSatisfy(settled)
        }
        return UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).compactMap(\.rootViewController).allSatisfy(settled)
    }

    /// Wait for a settled screen and activate once. An accepted press is not proof of navigation.
    static func press(anyOf labels: [String], prefix: Bool = false, _ what: String, goingBack: Bool = false,
                              until effect: () -> Bool) async {
        var pressed = false
        await FixtureCheck.wait(what, seconds: 12) {
            guard transitionsSettled() else { return false }
            if !pressed {
                pressed = labels.contains { activate($0, prefix: prefix, goingBack: goingBack) }
                return false
            }
            return effect()
        }
        TriggerFlowCheck.check(pressed && effect(), what)
    }
}
