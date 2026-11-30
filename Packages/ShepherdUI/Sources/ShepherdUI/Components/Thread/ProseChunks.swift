import SwiftUI

/// A long reply drawn a chunk at a time: every chunk but the last `eagerTail` a slot, so
/// only the ones near the viewport are built (and the ones scrolled far away are let go), and the last
/// chunks laid out for real, where a streaming reply grows and the thread follows it. A chunk
/// holds blocks 12pt apart (`SHAgentProse`); here it sits `SH.Space.l` under the chunk before it,
/// or `SH.Space.xs` (a list's item gap) when it carries on a list the chunk before it ended in.
///
/// The chunks before the tail are `SHProseChunkSlot`s in a plain stack, so the stack always knows
/// where every chunk is. A lazy stack of them would estimate the ones it has not built by the average of the ones it
/// has, and a few thousand points of error (a first chunk a little shorter than the rest, times a
/// hundred chunks) moves the content under the scroll view's bottom anchor, which lands the viewport
/// on chunks that are never shown and builds them. A slot is as tall as its chunk measured once
/// built, and before that as tall as its low estimate (`estimatedHeight`) scaled by how much taller the
/// chunks built so far came out. A slot builds its chunk within a screen of the visible area and lets it go
/// beyond three, keeping the height.
///
/// Identity is the keyed `ForEach`: a chunk keeps its `@State` (an inline gate, a fence's colors,
/// an open disclosure) while it stays in the same stack, and a new chunk starts fresh. One that
/// moves from the eager tail into the lazy stack as the reply grows is built again. `content`
/// returns one view per element.
public struct SHProseChunks<Element, ID: Hashable, Content: View>: View {
    let elements: [Element]
    let id: KeyPath<Element, ID>
    let continuesList: KeyPath<Element, Bool>
    let estimatedHeight: KeyPath<Element, Int>
    let eagerTail: Int
    let content: (Element) -> Content
    @State private var heights = SHProseHeights()

    /// `estimatedHeight` is a low estimate in points of how tall an element draws (`NativeRowHeight`), for a chunk not built yet.
    /// `eagerTail` is how many chunks at the end are laid out for real; the ones before them are
    /// slots. The default lays every chunk out, as one view would. A slot's height is an estimate until its
    /// chunk is built, and a reader scrolling up through them sees the text move under them when it
    /// corrects: so a host asks for it only where the chunks are too many to build at once, and where
    /// its scroll view has been shown to place one (iOS's transcript has not: its bottom anchor drew a
    /// long reply blank on iOS 27.0, and its row-id anchor can move text when a chunk is built).
    public init(_ elements: [Element], id: KeyPath<Element, ID>, continuesList: KeyPath<Element, Bool>,
                estimatedHeight: KeyPath<Element, Int>, eagerTail: Int = .max,
                content: @escaping (Element) -> Content) {
        self.elements = elements
        self.id = id
        self.continuesList = continuesList
        self.estimatedHeight = estimatedHeight
        self.eagerTail = eagerTail
        self.content = content
    }

    public var body: some View {
        let split = max(0, elements.count - max(1, eagerTail))
        VStack(alignment: .leading, spacing: 0) {
            if split > 0 {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(elements.prefix(split), id: id) { element in
                        SHProseChunkSlot(element: element, id: AnyHashable(element[keyPath: id]),
                                         estimate: CGFloat(element[keyPath: estimatedHeight]), gap: gap(element),
                                         heights: heights, content: content)
                            .shRaisedWhilePreviewing()
                    }
                }
                .shRaisedWhilePreviewing()
            }
            ForEach(elements.dropFirst(split), id: id) { element in
                content(element).padding(.top, gap(element)).shRaisedWhilePreviewing()
            }
        }
    }

    private func gap(_ element: Element) -> CGFloat {
        guard let first = elements.first, element[keyPath: id] != first[keyPath: id] else { return 0 }
        return element[keyPath: continuesList] ? SH.Space.xs : SH.Space.l
    }
}

/// How much taller the chunks built so far came out than their estimates: the scale an unbuilt chunk's estimate takes.
/// Observed only by the slots still on an estimate, and only when the scale moves a percent, so a chunk that
/// measures a little off leaves them be.
@MainActor @Observable
final class SHProseHeights {
    private(set) var scale: CGFloat = 1
    @ObservationIgnored private var samples: [AnyHashable: (estimate: CGFloat, height: CGFloat)] = [:]
    @ObservationIgnored private var estimates: CGFloat = 0
    @ObservationIgnored private var heights: CGFloat = 0

    func record(_ id: AnyHashable, estimate: CGFloat, height: CGFloat) {
        guard estimate > 0, height > 0 else { return }
        if let old = samples[id] {
            estimates -= old.estimate
            heights -= old.height
        }
        samples[id] = (estimate, height)
        estimates += estimate
        heights += height
        let next = min(max(heights / estimates, 0.5), 4)
        if abs(next - scale) > scale * 0.01 { scale = next }
    }
}

/// How far a slot is from the scroll view's visible area: its chunk is built `near` it, let go `far` from it.
private enum SHProseReach: Equatable {
    case near, between, far
}

/// One chunk before the tail: a frame of the chunk's measured height (its estimate until it has been built), holding the
/// chunk only while it is within a screen of the visible area. The frame, not the chunk, is what the stack around
/// it adds up, so the room is known whether the chunk is built or not.
private struct SHProseChunkSlot<Element, Content: View>: View {
    let element: Element
    let id: AnyHashable
    let estimate: CGFloat
    let gap: CGFloat
    let heights: SHProseHeights
    let content: (Element) -> Content
    @State private var measured: CGFloat?
    @State private var built = false

    var body: some View {
        Color.clear
            .frame(height: measured ?? (estimate * heights.scale).rounded())
            .overlay(alignment: .top) {
                if built {
                    SHProseChunkBuilder(element: element, content: content)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                            guard height > 0 else { return }
                            measured = height
                            heights.record(id, estimate: estimate, height: height)
                        }
                }
            }
            .onGeometryChange(for: SHProseReach.self) { proxy in
                let frame = proxy.frame(in: .scrollView)
                let screen = proxy.bounds(of: .scrollView)?.height ?? frame.height
                let away = max(frame.minY - screen, -frame.maxY, 0)
                return away <= screen ? .near : away <= screen * 3 ? .between : .far
            } action: { reach in
                switch reach {
                case .near: built = true
                case .far: built = false
                case .between: break
                }
            }
            .padding(.top, gap)
    }
}

/// Builds a chunk's view when the lazy stack asks for it, not when the slot is made.
private struct SHProseChunkBuilder<Element, Content: View>: View {
    let element: Element
    let content: (Element) -> Content

    var body: some View { content(element) }
}
