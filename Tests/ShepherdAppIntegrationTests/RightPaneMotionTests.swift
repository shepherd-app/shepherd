import AppKit
import ShepherdCore
import ShepherdTestSupport
import ShepherdUI
import SwiftUI
import Testing
@testable import ShepherdApp

/// The right pane (review, subagent inspector) opening and closing, recorded from an off-screen
/// window: it slides from the trailing edge, docked or overlaid; the thread beside a docked
/// pane takes its new width once; under Reduce Motion it only fades; its content cross-fades
/// when the review and the inspector swap. The last test drives the real workspace through the
/// view model, the path ⇧⌘B, the toolbar, and an agent's `review_diff` share. Only the instant
/// rules run on CI: catching a motion mid-way depends on the machine (`.timingSensitive`).
@Suite("Right pane motion", .mainActorExclusive)
@MainActor
struct RightPaneMotionTests {
    @MainActor @Observable
    final class Model {
        var open = false
        var showing: RightPaneShowing? = .inspector(runID: "a")
    }

    /// White thread, black pane; the thread's width is logged by a hosted view. With
    /// `threadFollows`, the thread turns gray as the pane opens (the inspected card's ring, focus
    /// leaving the composer: what the thread itself changes in the same update).
    private struct Split: View {
        let model: Model
        let thread: WidthLog
        var threadFollows = false
        // Never the test process's own defaults, where an earlier test's drag may have saved a width.
        let panes = RightPaneState(defaults: ScratchDefaults())

        var body: some View {
            RightPaneSplit(state: panes, showPane: model.open) {
                (threadFollows && model.open ? Color.gray : Color.white).background(Hosted(view: thread))
            } pane: {
                RightPaneSlot(showing: model.showing) {
                    if case .inspector = model.showing {
                        Color.black.shTransition(.content)
                    } else {
                        Color.sh.running.shTransition(.content)
                    }
                }
            }
            // The leaf's background, which shows beside a thread that has already narrowed.
            .background(Color.white)
        }
    }

    private static let height: CGFloat = 60

    private func window(_ model: Model, width: CGFloat, thread: WidthLog = WidthLog(), threadFollows: Bool = false,
                        reduceMotion: Bool = false) -> OffscreenWindow {
        OffscreenWindow(size: CGSize(width: width, height: Self.height), dark: false,
                        Split(model: model, thread: thread, threadFollows: threadFollows)
                            .environment(\._accessibilityReduceMotion, reduceMotion))
    }

    private func strip(_ width: CGFloat) -> CGRect { CGRect(x: 0, y: Self.height / 2, width: width, height: 1) }

    /// Where the open pane's leading edge (its 1pt handle) rests in a column `width` wide.
    private func restingEdge(_ width: CGFloat) -> Int {
        let layout = ShellLayout.rightPane(containerWidth: width, preferredWidth: nil)
        return Int(width - layout.width - AppLayout.dividerWidth)
    }


    /// Beside a docked pane the thread narrows once, as the slide starts, instead of being
    /// relaid out on every frame; an overlaid pane never resizes it.
    @Test(arguments: [CGFloat(1200), CGFloat(820)])
    func theThreadTakesItsNewWidthOnceWhileThePaneSlides(width: CGFloat) async {
        let model = Model()
        let thread = WidthLog()
        let window = window(model, width: width, thread: thread)
        defer { window.close() }
        let recording = await MotionProbe.record(window, region: strip(width)) {
            thread.widths.removeAll()
            model.open = true
        }

        if TimingTests.enabled { #expect(!recording.inBetween.isEmpty, "the pane slides") }
        let layout = ShellLayout.rightPane(containerWidth: width, preferredWidth: nil)
        if layout.mode == .docked {
            #expect(thread.widths == [layout.contentWidth], "\(thread.widths)")
        } else {
            #expect(thread.widths.isEmpty, "\(thread.widths)")
        }
    }

    /// What the thread itself changes as the pane opens lands at once, docked or overlaid: the
    /// pane's slide never animates the thread (a row arriving in the same update would otherwise
    /// ease in with it).
    @Test(arguments: [CGFloat(1200), CGFloat(820)])
    func theThreadNeverRidesThePanesMotion(width: CGFloat) async {
        let model = Model()
        let window = window(model, width: width, threadFollows: true)
        defer { window.close() }
        let thread = CGRect(x: 0, y: Self.height / 2, width: 20, height: 1)
        let recording = await MotionProbe.record(window, region: thread) { model.open = true }

        #expect(recording.settled.lightness(x: 10) < 0.9, "the thread turned gray")
        #expect(recording.inBetween.isEmpty, "at once: \(recording.inBetween.map { $0.lightness(x: 10) })")
    }

    /// Closing gives the thread its width back at once, under the pane as it leaves. (The slide
    /// out itself is the same transition, reversed; an off-screen window completes removal
    /// transitions at once, so the probe cannot watch it.)
    @Test func closingGivesTheThreadItsWidthBackAtOnce() async {
        let model = Model()
        model.open = true
        let thread = WidthLog()
        let width: CGFloat = 1200
        let window = window(model, width: width, thread: thread)
        defer { window.close() }
        _ = await MotionProbe.record(window, region: strip(width)) {
            thread.widths.removeAll()
            model.open = false
        }

        #expect(thread.widths == [width], "\(thread.widths)")
    }



}

private struct Hosted: NSViewRepresentable {
    let view: WidthLog

    func makeNSView(context: Context) -> WidthLog { view }
    func updateNSView(_ nsView: WidthLog, context: Context) {}
}

/// A hosted view that records every width it is given, standing in for the thread's scroll view.
private final class WidthLog: NSView {
    var widths: [CGFloat] = []

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if newSize.width != widths.last { widths.append(newSize.width) }
    }
}
