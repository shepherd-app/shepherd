import SwiftUI
import AppKit
import ShepherdUI
import ShepherdProtocol
import ShepherdRemote
import ShepherdViews

// The context meter (ContextIdeas › A: its own circle, beside Send), its details popover, and
// compactions in the thread. The presentation is derived in ShepherdRemote once per change;
// this maps it onto ShepherdUI's components.

extension SHContextDetailsModel {
    init(_ details: NativeContextDetails) {
        // The Mac's words (GXContext, GXContextFull): "claude-opus, 200K", "Compacts on its own at 184k",
        // "Instructions, AGENTS.md" with the file in mono, "The agent compacts on its own".
        let meta = details.meta.map { meta in
            var words = meta.components(separatedBy: " · ")
            if words.count > 1, words[words.count - 1].hasSuffix("k") { words[words.count - 1] = words[words.count - 1].uppercased() }
            return words.joined(separator: ", ")
        }
        let instructionsPrefix = "Instructions · "
        func row(_ row: NativeContextDetails.Row) -> Row {
            let named = row.label.hasPrefix(instructionsPrefix)
            return Row(part: Part(row.part), label: named ? "Instructions" : row.label, value: row.value,
                       children: row.children.map { Child(label: $0.label, value: $0.value) },
                       detail: named ? String(row.label.dropFirst(instructionsPrefix.count)) : nil)
        }
        func item(_ item: NativeContextDetails.Largest) -> Item {
            Item(id: item.entryID, kind: ItemKind(item.kind), label: item.label, value: item.value)
        }
        self.init(
            variant: Variant(details.variant), title: details.title, meta: meta, total: details.total, ofWindow: details.ofWindow,
            trailing: details.trailing, segments: details.segments.map { Segment(part: $0.part.map(Part.init), fraction: $0.fraction) },
            mark: details.mark, markLabel: details.autoCompactText.map { "Compacts on its own at \($0)" },
            rows: details.rows.map(row),
            free: details.free,
            items: details.largest.map(item),
            note: details.note?.replacingOccurrences(of: "The agent will compact on its own", with: "The agent compacts on its own"),
            emphasis: details.emphasis, footnote: details.footnote, showsSummary: details.summaryEntryID != nil,
            compactOffered: details.compactOffered, supportsCompactInstructions: details.supportsCompactInstructions)
        breakdown = details.breakdown.map { Breakdown(rows: $0.rows.map(row), free: $0.free, items: $0.largest.map(item), footnote: $0.footnote) }
    }
}

/// The ring beside Send. It reads only the store's meter, so it redraws when the usage changes
/// and never with a streamed chunk or a keystroke; equal inputs (the same store, the details open
/// or not) skip its body, whatever closure the control row hands it.
struct ContextMeterButton: View, Equatable {
    let store: NativeThreadStore
    let expanded: Bool
    let toggle: () -> Void

    nonisolated static func == (lhs: ContextMeterButton, rhs: ContextMeterButton) -> Bool {
        lhs.store === rhs.store && lhs.expanded == rhs.expanded
    }

    var body: some View {
        let _ = SHRenderProbe.tick("composer.contextMeter")
        if let meter = store.contextMeter {
            SHContextMeterButton(SHContextRingState(meter.ring), expanded: expanded, help: meter.helpText,
                                 accessibilityLabel: meter.accessibilityLabel, action: toggle)
                // 32pt, as the board draws it, in a row of 28pt controls without growing the row.
                .padding(.vertical, -(SHContextMetrics.buttonSize - SHComposerMetrics.actionSize) / 2)
        }
    }
}

/// The details the ring opens, above it (ContextDetails): Esc or a click outside closes it,
/// and it closes itself when a compaction it showed is done.
struct ContextDetailsPopover: View {
    let store: NativeThreadStore
    let active: Bool
    /// Scrolls the thread to an entry (a tool result, a compaction).
    let find: (String) -> Void
    let close: () -> Void

    var body: some View {
        if let details = store.contextDetails {
            let compacting = store.contextMeter?.ring == .compacting
            SHContextDetails(SHContextDetailsModel(details), actions: SHContextDetailsActions(
                compact: { keep in Task { await store.compact(instructions: keep) } },
                find: { id in find(id) },
                showSummary: {
                    guard let id = details.summaryEntryID else { return }
                    store.compactions.expand(id)
                    find(id)
                },
                compactEnabled: active && store.supports("compact") && !store.running,
                compactHelp: store.running ? "Compact once the agent has stopped: compacting ends its turn." : nil))
            .onExitCommand(perform: close)
            .onChange(of: compacting) { was, now in if was && !now { close() } }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Context")
        }
    }
}
