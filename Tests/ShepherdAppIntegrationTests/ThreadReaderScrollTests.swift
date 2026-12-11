import AppKit
import Foundation
import ShepherdProtocol
import ShepherdRemote
import ShepherdTestSupport
import SwiftUI
import Testing
@testable import ShepherdApp

/// A reader who leaves the tail of a following thread stays where they went, whatever moved them. macOS 26's scroll view moves itself
/// away from the tail as it settles a layout (`ThreadView`'s `settling`), and the thread lands it back; the same reading in a thread
/// that has been still is the reader's, by any input. Nothing here posts input to the system: the inputs are the scroll view's own
/// actions and a scroller's action, and an event "in hand" is one the scroll view's finder is told of.
@Suite("Thread reader scroll", .serialized, .mainActorExclusive,
       .enabled(if: ProcessInfo.processInfo.operatingSystemVersion.majorVersion < 27, "the repin of a shift is macOS 26's"))
@MainActor
struct ThreadReaderScrollTests {
    /// A scroller that says which part of it is held, as it is during a drag of the knob or a click in the track.
    private final class HeldScroller: NSScroller {
        var held = NSScroller.Part.knob
        override var hitPart: NSScroller.Part { held }
    }

    enum Input: String, CaseIterable {
        /// A scroll of the clip view by code: ⌘F and "jump to message" land this way, as do the guard's and the history's.
        case clipView
        /// Page Up, as the scroll view takes it from the key.
        case pageUp
        /// A drag of the scroller's knob (its action, as AppKit sends it).
        case scrollerKnob
        /// VoiceOver setting the scroll bar's value.
        case accessibility
        /// A drag selecting text past the top edge: the document autoscrolls.
        case autoscroll
    }

    private struct Rig {
        let thread: FakeThread
        let guardian: ThreadTailGuard
        let scroll: NSScrollView
        var clip: NSClipView { scroll.contentView }
        var distance: CGFloat { (scroll.documentView?.bounds.height ?? 0) - (clip.bounds.maxY - scroll.contentInsets.bottom) }
    }

    /// A long thread, resting at its tail, whose layout has not changed for longer than macOS 26's scroll view takes to settle it.
    private static func rig(turns: Int = 80) async throws -> Rig {
        let guardian = ThreadTailGuard()
        let thread = FakeThread(ListFixtures.threadSnapshot(turns: turns), size: CGSize(width: 900, height: 700), tailGuard: guardian)
        try await thread.waitUntilReady()
        let scroll = try #require(thread.scrollView)
        var last: CGFloat = 0, still = 0
        try await eventuallyOnMain("the thread to rest", timeout: .seconds(30), poll: .milliseconds(50)) {
            ListPerf.settle(thread.window)
            let height = scroll.documentView?.bounds.height ?? 0
            still = height == last ? still + 1 : 0
            last = height
            return still >= 12 && !guardian.layoutSettling
        }
        return Rig(thread: thread, guardian: guardian, scroll: scroll)
    }

    /// Lets the main queue and the scroll view's layout run for `duration`.
    private static func pump(_ rig: Rig, for duration: Duration) async throws {
        let end = ContinuousClock.now + duration
        while ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(30))
            ListPerf.settle(rig.thread.window)
        }
    }

    private static func scrollClip(_ rig: Rig, by delta: CGFloat) {
        let clip = rig.clip
        let target = NSRect(origin: NSPoint(x: 0, y: clip.bounds.origin.y + delta), size: clip.bounds.size)
        clip.scroll(to: clip.constrainBoundsRect(target).origin)
        rig.scroll.reflectScrolledClipView(clip)
    }

    private static func mouseDrag(at point: NSPoint, in window: OffscreenWindow) -> NSEvent {
        NSEvent.mouseEvent(with: .leftMouseDragged, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                           windowNumber: window.window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
    }

    /// `work` runs with `event` the one the application is handling, as a scroller's tracking loop or a key's dispatch has it.
    private static func inHand(_ event: NSEvent, _ work: () -> Void) {
        ThreadScrollViewFinder.Finder.currentEvent = { event }
        defer { ThreadScrollViewFinder.Finder.currentEvent = { NSApp.currentEvent } }
        work()
    }

    /// Where the reader rests: the clip view's offset, once it has stopped moving for a third of a second.
    private static func resting(_ rig: Rig) async throws -> CGFloat {
        var last = rig.clip.bounds.origin.y, still = 0
        try await eventuallyOnMain("the scroll view to rest", timeout: .seconds(20), poll: .milliseconds(50)) {
            ListPerf.settle(rig.thread.window)
            let now = rig.clip.bounds.origin.y
            still = abs(now - last) < 0.5 ? still + 1 : 0
            last = now
            return still >= 7
        }
        return last
    }

    @Test(arguments: Input.allCases)
    func aReaderWhoLeavesTheTailStaysWhereTheyWent(by input: Input) async throws {
        let rig = try await Self.rig()
        defer { rig.thread.close() }
        let window = rig.thread.window
        #expect(rig.guardian.following && abs(rig.distance) <= 1, "the thread follows its tail")

        switch input {
        case .clipView:
            Self.scrollClip(rig, by: -1500)
        case .pageUp:
            rig.scroll.pageUp(nil)
        case .scrollerKnob:
            let scroller = HeldScroller(frame: rig.scroll.verticalScroller?.frame ?? .zero)
            rig.scroll.verticalScroller = scroller
            rig.scroll.hasVerticalScroller = true
            rig.scroll.tile()
            scroller.doubleValue = 0.5
            scroller.sendAction(scroller.action, to: scroller.target)
        case .accessibility:
            rig.scroll.scrollerStyle = .legacy
            rig.scroll.hasVerticalScroller = true
            rig.scroll.tile()
            rig.scroll.verticalScroller?.setAccessibilityValue(0.5)
        case .autoscroll:
            let document = try #require(rig.scroll.documentView)
            for _ in 0..<12 {
                let above = document.convert(NSPoint(x: 100, y: rig.clip.bounds.origin.y - 60), from: rig.clip)
                document.autoscroll(with: Self.mouseDrag(at: document.convert(above, to: nil), in: window))
            }
        }
        try await eventuallyOnMain("\(input) to take the reader away from the tail", poll: .milliseconds(30)) {
            defer { ListPerf.settle(window) }
            return rig.distance > NativeScrollFollower.threshold
        }

        let rest = try await Self.resting(rig)
        try await Self.pump(rig, for: .milliseconds(1500))
        #expect(rig.distance > NativeScrollFollower.threshold, "the reader is still away from the tail: \(rig.distance)")
        #expect(abs(rig.clip.bounds.origin.y - rest) < 1, "and nothing moved them: at \(rig.clip.bounds.origin.y), they rested at \(rest)")
        #expect(!rig.guardian.following, "the thread no longer follows the tail")
    }

    /// The scroll view's own move away from the tail, as it settles a layout that has just changed, lands back on the tail (the restore
    /// of a thread's rows depends on it: `ThreadReloadFirstFrameTests`). The same move made as the reader's event is handled is theirs.
    @Test(arguments: [false, true])
    func aMoveInALayoutThatIsStillSettlingIsLandedBackUnlessTheReadersEventMadeIt(eventInHand: Bool) async throws {
        let rig = try await Self.rig()
        defer { rig.thread.close() }
        var next = ListFixtures.threadSnapshot(turns: 81)
        next.revision += 1
        await rig.thread.serve(next)
        // The layout changes, and is still for a third of a second before the move: a reading that carried both would be a layout's.
        var last: CGFloat = 0, still = 0
        try await eventuallyOnMain("the layout to change and come to rest", poll: .milliseconds(50)) {
            ListPerf.settle(rig.thread.window)
            let height = rig.scroll.documentView?.bounds.height ?? 0
            still = rig.guardian.layoutSettling && height == last ? still + 1 : 0
            last = height
            return still >= 6
        }
        try #require(rig.guardian.layoutSettling, "the layout changed lately")

        let drag = Self.mouseDrag(at: NSPoint(x: 100, y: 100), in: rig.thread.window)
        if eventInHand {
            Self.inHand(drag) { Self.scrollClip(rig, by: -400) }
        } else {
            Self.scrollClip(rig, by: -400)
        }
        try await Self.pump(rig, for: .milliseconds(1200))
        if eventInHand {
            #expect(rig.distance > NativeScrollFollower.threshold, "the reader who dragged away stays: \(rig.distance)")
        } else {
            #expect(abs(rig.distance) <= NativeScrollFollower.repinSlack, "a move the scroll view made is landed back on the tail: \(rig.distance)")
        }
    }
}
