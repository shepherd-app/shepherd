import QuartzCore
import SwiftUI
import Testing
@testable import ShepherdUI

/// Shepherd Design motion: the board's durations as anchors, the springs behind them, and what
/// Reduce Motion leaves.
@Suite("Shepherd Design motion")
struct MotionTests {
    typealias Motion = SH.Motion

    @Test func onlyTheGlowTheShimmerAndThePulseLoop() {
        #expect(Motion.allCases.filter(\.isContinuous) == [.glow, .shimmer, .pulse])
        #expect(Motion.allCases.filter(\.isContinuous).allSatisfy { $0.spring == nil })
    }

    /// Anything that moves layout or slides from an edge is critically damped: a pane never
    /// pulls away from the window's edge, a row never overshoots its slot.
    @Test(arguments: [Motion.hover, .content, .disclosure, .list, .pane, .sheet, .scroll])
    func layoutMotionsNeverOvershoot(_ motion: Motion) throws {
        let spring = try #require(motion.spring)
        #expect(spring.bounce == 0)
        for step in 0...40 {
            let time = motion.duration * 3 * Double(step) / 40
            #expect(spring.value(target: 1.0, time: time) <= 1 + 1e-9)
        }
    }

    @Test(arguments: [Motion.overlay, .emphasis])
    func overlaysAndThePopBounce(_ motion: Motion) throws {
        let spring = try #require(motion.spring)
        #expect(spring.bounce > 0)
        let peak = (0...60).map { spring.value(target: 1.0, time: motion.duration * 3 * Double($0) / 60) }.max() ?? 0
        #expect(peak > 1)
    }

    /// The anchor is when a change reads as done: by then every spring is within 5% of its
    /// target, and the tail settles well inside a second.
    @Test(arguments: Motion.allCases.filter { !$0.isContinuous })
    func springsReadAsDoneByTheirAnchor(_ motion: Motion) throws {
        let spring = try #require(motion.spring)
        #expect(abs(spring.value(target: 1.0, time: motion.duration) - 1) < 0.05)
        #expect(spring.settlingDuration < 3 * motion.duration)
    }

    @Test(arguments: [
        (Motion.hover, Motion.hover.animation(reduceMotion: false)), (.content, Motion.content.animation(reduceMotion: false)),
        (.disclosure, Motion.crossFade), (.list, Motion.crossFade), (.pane, Motion.crossFade),
        (.overlay, Motion.crossFade), (.sheet, Motion.crossFade),
        (.emphasis, nil), (.scroll, nil), (.glow, nil), (.shimmer, nil), (.pulse, nil),
    ])
    func reduceMotionKeepsFadesAndDropsMovement(_ motion: Motion, animation: Animation?) {
        #expect(motion.animation(reduceMotion: true) == animation)
    }

    @Test(arguments: [
        (Motion.pane, nil, Motion.TransitionStyle.slide(.trailing)), (.pane, .leading, .slide(.leading)),
        (.sheet, nil, .rise(.bottom)), (.sheet, .top, .rise(.top)),
        (.disclosure, nil, .nudge(.top)), (.list, nil, .nudge(.top)), (.list, .bottom, .nudge(.bottom)),
        (.overlay, nil, .grow(.top)), (.overlay, .bottom, .grow(.bottom)),
        (.emphasis, nil, .pop), (.hover, nil, .fade), (.content, .leading, .fade),
        (.scroll, nil, .identity), (.glow, nil, .identity), (.shimmer, nil, .identity),
        (.pulse, nil, .identity),
    ] as [(Motion, Edge?, Motion.TransitionStyle)])
    func transitionsComeFromTheirEdges(_ motion: Motion, edge: Edge?, style: Motion.TransitionStyle) {
        #expect(motion.transitionStyle(reduceMotion: false, edge: edge) == style)
    }

    @Test func anOverlayGrowsFromItsAnchor() {
        #expect(Motion.overlay.transitionStyle(reduceMotion: false, anchor: .bottomLeading) == .grow(.bottomLeading))
        #expect(Motion.overlay.transitionStyle(reduceMotion: true, anchor: .bottomLeading) == .fade)
        #expect(Motion.pane.transitionStyle(reduceMotion: false, anchor: .bottomLeading) == .slide(.trailing))
    }

    /// Under Reduce Motion nothing slides, rises, nudges, grows, or pops.
    @Test(arguments: Motion.allCases)
    func reduceMotionTurnsMovementIntoAFade(_ motion: Motion) {
        for edge in [nil, Edge.top, .bottom, .leading, .trailing] {
            let style = motion.transitionStyle(reduceMotion: true, edge: edge)
            #expect(style == .fade || style == .identity, "\(motion) from \(String(describing: edge)): \(style)")
        }
    }

    @Test(arguments: [
        (SH.ContentMotion.numeric(), ContentTransition.numericText(countsDown: false), ContentTransition.opacity),
        (.numeric(countsDown: true), .numericText(countsDown: true), .opacity),
        (.interpolate, .interpolate, .interpolate),
        (.symbol, .symbolEffect(.replace), .opacity),
        (.crossFade, .opacity, .opacity),
    ])
    func contentChangesStopMovingUnderReduceMotion(_ motion: SH.ContentMotion, normal: ContentTransition, reduced: ContentTransition) {
        #expect(motion.contentTransition(reduceMotion: false) == normal)
        #expect(motion.contentTransition(reduceMotion: true) == reduced)
    }

    /// The render server plays the glow from keyframes: the clock's curve, sampled evenly over
    /// one period and closed where it began, so the pulse is the cosine it was.
    @Test func theGlowsKeyframesFollowItsCurve() {
        let frames = SHPhase.glowKeyframes(count: 64)
        #expect(frames.values.count == 65 && frames.keyTimes.count == 65)
        #expect(frames.keyTimes.first == 0 && frames.keyTimes.last == 1)
        #expect(abs(frames.values[0] - 1) < 1e-9 && abs(frames.values[64] - 1) < 1e-9)
        #expect(abs(frames.values[32] - 0.35) < 1e-9)
        #expect(abs(frames.values[16] - 0.675) < 1e-9)
        #expect(abs(frames.values[48] - 0.675) < 1e-9)
        // Linear between frames, the pulse never strays a percent from the cosine.
        for step in 0..<640 {
            let fraction = Double(step) / 640
            let index = Int(fraction * 64)
            let local = fraction * 64 - Double(index)
            let interpolated = frames.values[index] + (frames.values[index + 1] - frames.values[index]) * local
            let exact = SHPhase.glowOpacity(Date(timeIntervalSinceReferenceDate: fraction * Motion.glow.duration))
            #expect(abs(interpolated - exact) < 0.01)
        }
    }

    /// SHFoundations: the shimmer is 1.8s linear, live text only. The highlight moves from
    /// before the text to past it at a constant pace, so each pass starts and ends on plain
    /// tertiary text and the loop has no seam.
    @Test func theShimmersHighlightCrossesItsTextAtAConstantPace() {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        #expect(Motion.shimmer.animation(reduceMotion: false) == .linear(duration: 1.8).repeatForever(autoreverses: false))
        #expect(SHPhase.shimmerCenter(start) == SHPhase.shimmerStart)
        #expect(abs(SHPhase.shimmerCenter(start.addingTimeInterval(0.9)) - 0.5) < 1e-9)
        let first = SHPhase.shimmerPoints(center: SHPhase.shimmerStart), last = SHPhase.shimmerPoints(center: SHPhase.shimmerEnd)
        #expect(first.end.x <= 0 && last.start.x >= 1, "the text is outside the band at both ends of a pass")
    }

    @Test func theShimmersBandSlidesOnTheRenderServerInStepWithTheClock() throws {
        let now = Date(timeIntervalSinceReferenceDate: 0.45)
        let group = SHLayerMotion.shimmer(now: now)
        #expect(group.duration == Motion.shimmer.duration && group.repeatCount == .infinity)
        #expect(abs(group.timeOffset - 0.45) < 1e-9)
        let keyPaths = (group.animations ?? []).compactMap { ($0 as? CABasicAnimation)?.keyPath }
        #expect(keyPaths == ["startPoint", "endPoint"])
    }
}
