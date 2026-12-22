import SwiftUI
import UIKit
import ShepherdRemote

/// The overlaid sidebar's swipes (`PadShell`): in from the leading edge to show it, leftward on the card or the scrim to put
/// it away. The system split view had them; the card is ours. Each settles as its button does: the card does not track the finger.
struct PadSidebarSwipe: UIGestureRecognizerRepresentable {
    /// True shows the sidebar, from the screen's edge only so sideways scrolling keeps its drags; false puts it away.
    let opening: Bool
    let enabled: Bool
    let perform: () -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator(opening: opening) }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let recognizer: UIPanGestureRecognizer
        if opening {
            let edge = UIScreenEdgePanGestureRecognizer()
            edge.edges = .left
            recognizer = edge
        } else {
            recognizer = UIPanGestureRecognizer()
        }
        recognizer.maximumNumberOfTouches = 1
        recognizer.delegate = context.coordinator
        recognizer.isEnabled = enabled
        return recognizer
    }

    func updateUIGestureRecognizer(_ recognizer: UIPanGestureRecognizer, context: Context) {
        recognizer.isEnabled = enabled
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        guard recognizer.state == .ended else { return }
        if PadSplitLayout.sidebarSwipeTakes(translation: recognizer.translation(in: recognizer.view).x,
                                            velocity: recognizer.velocity(in: recognizer.view).x, opening: opening) {
            perform()
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        private let opening: Bool

        init(opening: Bool) {
            self.opening = opening
            super.init()
        }

        /// The edge's recognizer is already one-way; the card's leaves every drag but a leftward one to the list and its rows.
        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard !opening, let pan = recognizer as? UIPanGestureRecognizer else { return true }
            return PadSplitLayout.sidebarSwipeBegins(velocity: pan.velocity(in: pan.view))
        }

        /// Scrolling waits for this one to give up, which it does at once for any other drag.
        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            other is UIPanGestureRecognizer && other.view is UIScrollView
        }
    }
}
