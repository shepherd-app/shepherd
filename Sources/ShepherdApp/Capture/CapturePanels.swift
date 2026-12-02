import AppKit
import SwiftUI
import ShepherdUI

/// A floating panel over every app: borderless, non-activating, on every Space and over
/// full-screen apps, above the menu bar. It never takes focus from the app in front unless it is
/// one that asks for typing (`takesKeys`: the review's note, the permissions sheet's buttons).
final class CapturePanel: NSPanel {
    private let takesKeys: Bool

    init(frame: NSRect, takesKeys: Bool) {
        self.takesKeys = takesKeys
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        becomesKeyOnlyIfNeeded = !takesKeys
        animationBehavior = .none
    }

    override var canBecomeKey: Bool { takesKeys }
    override var canBecomeMain: Bool { false }
}

/// A hosting view that answers the first click: a capture panel is never the key window of an
/// active app, and its buttons must work on the click that reaches them.
final class CaptureHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// The overlay over the recording screen: draws the ink, and while ⇧ is held (or a mark is being
/// drawn) takes the pointer; otherwise every click goes through to the app underneath.
final class CaptureOverlayView: NSView {
    weak var controller: CaptureController?

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    /// Its SwiftUI drawing never takes a click: this view does.
    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }

    private func local(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }

    override func mouseDown(with event: NSEvent) {
        MainActor.assumeIsolated { controller?.pointerDown(local(event)) }
    }

    override func mouseDragged(with event: NSEvent) {
        MainActor.assumeIsolated { controller?.pointerDragged(local(event)) }
    }

    override func mouseUp(with event: NSEvent) {
        MainActor.assumeIsolated { controller?.pointerUp(local(event)) }
    }
}

/// The capture's panels: permissions, the overlay and capsule while recording, the review, and a
/// failure note. Each hugs its SwiftUI content (`resize`), pinned to the top center of its screen.
@MainActor
final class CapturePanels {
    private unowned let controller: CaptureController
    private var permissions: CapturePanel?
    private var overlay: CapturePanel?
    private var capsule: CapturePanel?
    private var review: CapturePanel?
    private var failure: CapturePanel?
    private var finishing: CapturePanel?
    private var screen: NSScreen?

    init(controller: CaptureController) {
        self.controller = controller
    }

    // MARK: Showing

    func showPermissions(on screen: NSScreen) {
        closePermissions()
        let view = CapturePermissionsSheet(controller: controller) { [weak self] size in self?.resize(self?.permissions, to: size) }
        permissions = present(view, on: screen, takesKeys: true)
    }

    func showRecording(on screen: NSScreen) {
        closeRecording()
        self.screen = screen
        let overlay = CapturePanel(frame: screen.frame, takesKeys: false)
        let host = CaptureOverlayView(frame: NSRect(origin: .zero, size: screen.frame.size))
        host.controller = controller
        let ink = NSHostingView(rootView: CaptureInkLayer(controller: controller).environment(\.colorScheme, .light))
        ink.frame = host.bounds
        ink.autoresizingMask = [.width, .height]
        host.addSubview(ink)
        overlay.contentView = host
        overlay.ignoresMouseEvents = true
        // The ink is the light appearance's deep orange, as the frame draws it.
        overlay.appearance = NSAppearance(named: .aqua)
        overlay.orderFrontRegardless()
        self.overlay = overlay
        let view = CaptureCapsuleStack(controller: controller) { [weak self] size in self?.resize(self?.capsule, to: size) }
        let capsule = present(view, on: screen, takesKeys: false)
        // Over the overlay, so its buttons are never under the ink.
        capsule.level = NSWindow.Level(rawValue: overlay.level.rawValue + 1)
        self.capsule = capsule
    }

    func showReview(_ model: CaptureReviewModel, on screen: NSScreen) {
        closeFinishing()
        closeReview()
        let maxHeight = Self.reviewMaxHeight(visibleHeight: screen.visibleFrame.height)
        let view = CaptureReviewPanel(controller: controller, model: model, maxHeight: maxHeight) { [weak self] size in
            self?.resize(self?.review, to: size)
        }
        let panel = present(view, on: screen, takesKeys: true)
        panel.makeKeyAndOrderFront(nil)
        review = panel
    }

    func showFailure(on screen: NSScreen) {
        closeFinishing()
        closeFailure()
        let view = CaptureFailureNote(controller: controller) { [weak self] size in self?.resize(self?.failure, to: size) }
        failure = present(view, on: screen, takesKeys: false)
    }

    func showFinishing(on screen: NSScreen) {
        closeFinishing()
        let view = CaptureFinishingNote { [weak self] size in self?.resize(self?.finishing, to: size) }
        finishing = present(view, on: screen, takesKeys: false)
        NSAccessibility.post(element: finishing as Any, notification: .announcementRequested,
                             userInfo: [.announcement: "Making key frames", .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }

    func focusReview() { review?.makeKeyAndOrderFront(nil) }

    /// The overlay's and the capsule's window numbers, which the screenshot leaves out.
    var recordingWindows: Set<CGWindowID> {
        Set([overlay, capsule].compactMap { $0.map { CGWindowID($0.windowNumber) } })
    }

    /// Clicks reach the overlay only while ⇧ is held or a mark is under way.
    func overlayTakesPointer(_ takes: Bool) {
        guard let overlay, overlay.ignoresMouseEvents == takes else { return }
        overlay.ignoresMouseEvents = !takes
    }

    // MARK: Closing

    func closePermissions() { permissions?.orderOut(nil); permissions = nil }
    func closeReview() { review?.orderOut(nil); review = nil }
    func closeFailure() { failure?.orderOut(nil); failure = nil }
    func closeFinishing() { finishing?.orderOut(nil); finishing = nil }

    func closeRecording() {
        overlay?.orderOut(nil)
        capsule?.orderOut(nil)
        overlay = nil
        capsule = nil
    }

    func closeAll() {
        closePermissions()
        closeRecording()
        closeReview()
        closeFailure()
        closeFinishing()
    }

    // MARK: Placing

    private func present<V: View>(_ view: V, on screen: NSScreen, takesKeys: Bool) -> CapturePanel {
        let host = CaptureHostingView(rootView: AnyView(view))
        let size = host.fittingSize
        let panel = CapturePanel(frame: Self.frame(for: size, on: screen), takesKeys: takesKeys)
        panel.contentView = host
        panel.orderFrontRegardless()
        self.screen = screen
        return panel
    }

    private func resize(_ panel: CapturePanel?, to size: CGSize) {
        guard let panel, let screen = panel.screen ?? screen, size.width > 0, size.height > 0 else { return }
        let frame = Self.frame(for: size, on: screen)
        if panel.frame != frame { panel.setFrame(frame, display: true) }
    }

    /// The review card's tallest: the visible height less the inset at the top, the same at the
    /// bottom, and the room `captureSized` leaves around the card for its shadow.
    static func reviewMaxHeight(visibleHeight: CGFloat) -> CGFloat {
        max(0, visibleHeight - AppLayout.captureTopInset * 2 - SH.Space.xl * 2)
    }

    /// Centered at the top of `screen`, just under the menu bar.
    static func frame(for size: CGSize, on screen: NSScreen) -> NSRect {
        frame(for: size, screen: screen.frame, visible: screen.visibleFrame)
    }

    /// Centered at the top of the visible frame, just under the menu bar, never taller than it nor
    /// below its bottom.
    static func frame(for size: CGSize, screen: CGRect, visible: CGRect) -> NSRect {
        let height = min(size.height.rounded(.up), visible.height)
        let y = max(visible.minY, (visible.maxY - AppLayout.captureTopInset - height).rounded())
        return NSRect(x: (screen.midX - size.width / 2).rounded(), y: y, width: size.width.rounded(.up), height: height)
    }
}
