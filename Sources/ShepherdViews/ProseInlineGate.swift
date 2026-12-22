import Foundation
import os
import SwiftUI
import ShepherdUI
import ShepherdRemote

/// Inline Markdown off the main actor: when a prose view's blocks change and the text not yet
/// parsed reaches `offMainBytes`, it parses in a detached task. Prose already on screen keeps
/// its last blocks drawn meanwhile; prose seen for the first time (cold) draws that text plain,
/// unparsed, until its parse lands. The parses are kept with the blocks they draw, whatever the
/// cache admitted, so styling them never parses on the main actor. One parse at a time: chunks
/// that arrive meanwhile are skipped for the newest, which parses next once it lands. A change
/// drawn at once (a small one) cancels the parse in flight, and a generation drops its late
/// result, so nothing older ever replaces it. A cancelled parse keeps the gate's one slot until
/// its work has actually exited (Foundation's Markdown parse ignores cancellation within a
/// text), then wakes the view so the newest blocks parse next: parses never overlap. Keeps
/// only the drawn blocks' parses.
@MainActor public final class ProseInlineGate {
    /// Instruments, under the app's own "Input" category.
    private static let signposts = OSSignposter(subsystem: Bundle.main.bundleIdentifier ?? "Shepherd", category: "Input")
    public typealias Prepare = @Sendable ([String]) async -> [String: AttributedString]
    public static let offMainBytes = NativeThreadStore.offMainProseBytes

    /// Blocks to draw and the inline parses kept for them.
    public struct Shown {
        public let blocks: [NativeMarkdownBlock]
        public internal(set) var parsed: [String: AttributedString] = [:]
        /// Texts drawn plain until their parse lands (cold prose).
        public internal(set) var plain: Set<String> = []

        @MainActor public func attributed(_ text: String) -> AttributedString {
            plain.contains(text) ? AttributedString(text) : SHProseInline.attributed(text, parsed: parsed[text])
        }
    }

    public private(set) var shown: Shown?
    private var preparing: Task<Void, Never>?
    private var generation = 0
    private let prepare: Prepare
    /// Parses handed off main (tests).
    public private(set) var offMainParses = 0
    /// A parse holds the slot, current or cancelled, until its work exits (tests).
    public var isPreparing: Bool { preparing != nil }

    public init(prepare: @escaping Prepare = { await SHProseInline.prepare($0) }) {
        self.prepare = prepare
    }

    isolated deinit { preparing?.cancel() }

    /// What to draw for `blocks`; `landed` is called (on the main actor) when a deferred parse is ready.
    public func blocks(for blocks: [NativeMarkdownBlock], landed: @escaping @MainActor () -> Void) -> Shown {
        if let shown, shown.blocks == blocks {
            // Back to what is drawn (A -> B -> A): the parse for B must never land over it.
            if let preparing {
                preparing.cancel()
                generation &+= 1
            }
            return shown
        }
        let texts = ProseBlocks.inlineTexts(blocks)
        // Parses kept for texts these blocks still draw (an earlier paragraph while the last one grows).
        let drawn = Set(texts)
        let kept = shown?.parsed.filter { drawn.contains($0.key) } ?? [:]
        var seen: Set<String> = []
        let missing = texts.filter { kept[$0] == nil && seen.insert($0).inserted && !SHProseInline.isPrepared($0) }
        guard missing.reduce(0, { $0 + $1.utf8.count }) >= Self.offMainBytes else {
            // The slot stays taken until the cancelled work exits.
            preparing?.cancel()
            generation &+= 1
            let next = Shown(blocks: blocks, parsed: kept)
            shown = next
            return next
        }
        if preparing == nil {
            offMainParses += 1
            generation &+= 1
            let generation = generation
            let prepare = prepare
            preparing = Task { [weak self] in
                let interval = Self.signposts.beginInterval("inline markdown prepare")
                let parsed = await prepare(missing)
                Self.signposts.endInterval("inline markdown prepare", interval)
                guard let self else { return }
                self.preparing = nil
                // A superseded parse only frees the slot; the wake lets the newest blocks parse next.
                if !Task.isCancelled, self.generation == generation {
                    self.shown = Shown(blocks: blocks, parsed: kept.merging(parsed) { $1 })
                }
                landed()
            }
        }
        return shown ?? Shown(blocks: blocks, parsed: kept, plain: Set(missing))
    }
}
