import SwiftUI

#Preview("Loop chart and steps") {
    SHPreviewBoth {
        VStack(alignment: .leading, spacing: SH.Space.xl) {
            LoopMetricChart(points: (0..<30).map { LoopChartPoint(x: Double($0), y: 470 - Double($0) * 2 + Double($0 % 3) * 4) },
                            target: 300, targetLabel: "target 300 ms",
                            marks: [LoopChartMark(x: 10, label: "#302"), LoopChartMark(x: 22, label: "#311")])
                .frame(height: SHLoopMetrics.chartHeight)
            LoopCycleSteps([LoopStripStep("Suggest", word: "Done, 4m", state: .done, action: "Open thread"),
                            LoopStripStep("Solutions", word: "Done, 11m", state: .done, action: "Open thread"),
                            LoopStripStep("Pick", word: "Waits on you", state: .current, attention: true, action: "Pick an option"),
                            LoopStripStep("Build", word: "After your pick", state: .later),
                            LoopStripStep("Reflect", word: "After the PR merges", state: .later)]) { _ in }
        }
        .frame(width: 640)
    }
}

#Preview("Loop rows") {
    SHPreviewBoth {
        VStack(alignment: .leading, spacing: SH.Space.l) {
            LoopDigestStrip(subtitle: "Digest at 09:00 · since yesterday",
                            items: [LoopDigestItem(id: "a", name: "Checkout latency", line: "418 → 412 ms", note: "pick waits", noteAttention: true),
                                    LoopDigestItem(id: "b", name: "CI health", line: "97%, goal met", note: "watching")]) {}
            LoopSuggestionRow(number: 1, title: "Cache tax rates per region",
                              detail: "The tax service is called on every cart update.", evidence: "trace checkout/tax 248 ms p95",
                              status: "3 options", statusTone: .attention, note: "Pick one") {}
            LoopSuggestionRow(number: 3, title: "Drop the duplicate address validation", detail: "", status: "Dismissed",
                              statusTone: .quiet, note: "\u{201C}Needed for Apple Pay\u{201D}", dimmed: true)
            HStack(alignment: .top, spacing: SH.Space.l) {
                LoopOptionCard(letter: "A", title: "Precompute at deploy", summary: "Bake a rate table into the build.",
                               pros: ["Fastest"], cons: ["Stale for a day"], facts: [LoopFact("Scope", "5 files")], selected: false) {}
                LoopOptionCard(letter: "B", title: "In-memory cache", summary: "Cache each region's rates.", pros: ["Small change"],
                               facts: [LoopFact("Risk", "Low")], recommended: true, selected: true) {}
            }
            LoopJournalRow(leading: "Today", leadingDetail: "09:15", title: "Cycle 7 · 3 options ready", detail: "Solutions thread · 11m")
            LoopLessonCard(caption: "Pinned by you", text: "Don't touch the payment SDK until the Q1 upgrade.")
        }
        .frame(width: 640)
    }
}
