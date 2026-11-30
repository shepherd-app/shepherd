import AppKit
import ShepherdTestSupport
import SwiftUI
import Testing
@testable import ShepherdUI

/// A finished table measures its cells once. Resizing the thread changes the width it is offered,
/// which re-measures its rows (their heights), never its columns (`prose.tableMeasure`).
@Suite("Prose table", .mainActorExclusive)
@MainActor
struct ProseTableTests {
    @Test func aFinishedTableIsNotMeasuredAgainWhenTheThreadResizes() async throws {
        let table = Self.table(rows: 20)
        let cells = table.columns * (table.rows.count + 1)

        // Counting from before the window opens: the first build is the only one that measures.
        SHRenderProbe.start()
        defer { SHRenderProbe.stop() }
        let window = OffscreenWindow(size: CGSize(width: 560, height: 900), dark: false, TableHost(table: table))
        defer { window.close() }
        var widths = [try await Self.settledCard(window, near: 560)]
        let built = SHRenderProbe.count("prose.tableMeasure")
        #expect(built == cells, "the first build measures each cell once: \(SHRenderProbe.counts)")

        for width in [607, 653, 700, 653, 607, 560] as [CGFloat] {
            window.window.setContentSize(CGSize(width: width, height: 900))
            widths.append(try await Self.settledCard(window, near: width))
        }
        let resized = SHRenderProbe.count("prose.tableMeasure")
        #expect(resized == cells, "a width change measures rows, not cells: \(SHRenderProbe.counts)")
        #expect(widths.max()! - widths.min()! > 100, "the columns really changed width: \(widths)")
        #expect(widths.first == widths.last, "the same width lays out the same: \(widths)")
    }

    /// A table that grows by rows measures only the new cells, yet lays out exactly as a fresh build
    /// of the same table does (the width and word floors included); an edit measures it afresh.
    @Test func aTableThatGrowsMeasuresOnlyItsNewRows() async throws {
        let columns = 3
        let model = TableModel(Self.table(rows: 6))
        SHRenderProbe.start()
        defer { SHRenderProbe.stop() }
        let window = OffscreenWindow(size: CGSize(width: 420, height: 900), dark: false, GrowingTableHost(model: model))
        defer { window.close() }
        _ = try await Self.settledCard(window, near: 420)
        #expect(SHRenderProbe.count("prose.tableMeasure") == columns * 7, "\(SHRenderProbe.counts)")

        // A row like an earlier one changes no column's width, so only its own cells are measured:
        // none of the rows above it are, for their width or their height.
        let heights = SHRenderProbe.count("prose.tableHeight")
        var grown = model.table
        grown.rows.append(grown.rows[0])
        model.table = grown
        _ = try await Self.settledCard(window, near: 420)
        #expect(SHRenderProbe.count("prose.tableMeasure") == columns * 8, "\(SHRenderProbe.counts)")
        #expect(SHRenderProbe.count("prose.tableHeight") == heights + columns, "same widths keep the rows' heights: \(SHRenderProbe.counts)")

        // A row whose one long word sets a column's floor, so a stale floor would show in the width.
        grown.rows.append(["short", "tiny", AttributedString("x" + String(repeating: "y", count: 60))])
        model.table = grown
        let incremental = try await Self.settledCard(window, near: 420)
        #expect(SHRenderProbe.count("prose.tableMeasure") == columns * 9,
                "an append measures only the added cells: \(SHRenderProbe.counts)")

        // An edit to an earlier cell, a header change or a new column measures every cell again.
        var edited = grown
        edited.rows[2][1] = AttributedString("edited")
        let before = SHRenderProbe.count("prose.tableMeasure")
        model.table = edited
        _ = try await Self.settledCard(window, near: 420)
        #expect(SHRenderProbe.count("prose.tableMeasure") == before + columns * 9, "an edit falls back: \(SHRenderProbe.counts)")
        model.table = grown
        let restored = try await Self.settledCard(window, near: 420)
        #expect(restored == incremental, "the same table lays out the same: \(restored) vs \(incremental)")

        // A fresh build of the grown table agrees with the one that grew.
        let fresh = OffscreenWindow(size: CGSize(width: 420, height: 900), dark: false,
                                    GrowingTableHost(model: TableModel(grown)))
        defer { fresh.close() }
        let direct = try await Self.settledCard(fresh, near: 420)
        #expect(direct == incremental, "grown \(incremental) vs fresh \(direct)")
    }

    /// A table's own body runs once for a build: its card draws again as the offered width and the grid's width land, and that
    /// is the card's (`prose.tableCard`), so a chunk that builds a table counts it once.
    @Test func aTableBuildsItsBodyOnce() async throws {
        let table = Self.table(rows: 4)
        SHRenderProbe.start()
        defer { SHRenderProbe.stop() }
        let window = OffscreenWindow(size: CGSize(width: 560, height: 900), dark: false, TableHost(table: table))
        defer { window.close() }
        _ = try await Self.settledCard(window, near: 560)
        #expect(SHRenderProbe.count("prose.table") == 1, "\(SHRenderProbe.counts)")
        #expect(SHRenderProbe.count("prose.tableCell") == table.columns * (table.rows.count + 1),
                "the cells are built once: \(SHRenderProbe.counts)")
    }

    @Test func appendedRowsAreRecognisedOnlyWhenNothingElseChanged() {
        let base = Self.table(rows: 3)
        func inputs(_ table: SHProseTable, size: SHProseSize = .regular, scale: CGFloat = 1) -> SHTableLayout.Inputs {
            .init(table: table, size: size, scale: scale, dynamicType: .large)
        }
        var more = base
        more.rows.append(base.rows[0])
        #expect(inputs(more).appended(to: inputs(base)) == 3)
        more.markdown = "different copy text"
        #expect(inputs(more).appended(to: inputs(base)) == 3, "Copy's text is no measurement")

        var edited = more
        edited.rows[1][0] = "edited"
        #expect(inputs(edited).appended(to: inputs(base)) == nil)
        var header = more
        header.header[0] = "Renamed"
        #expect(inputs(header).appended(to: inputs(base)) == nil)
        var aligned = more
        aligned.alignments[0] = .trailing
        #expect(inputs(aligned).appended(to: inputs(base)) == nil)
        var wider = more
        wider.header.append("Extra")
        wider.alignments.append(.leading)
        #expect(inputs(wider).appended(to: inputs(base)) == nil)
        var ragged = more
        ragged.rows[3].removeLast()
        #expect(inputs(ragged).appended(to: inputs(base)) == nil)
        #expect(inputs(more, scale: 1.2).appended(to: inputs(base)) == nil)
        #expect(inputs(more, size: .small).appended(to: inputs(base)) == nil)
        #expect(inputs(base).appended(to: inputs(more)) == nil, "fewer rows is a different table")
        #expect(inputs(base).appended(to: inputs(base)) == nil)
    }

    /// The table's card once it fits the window (the offer, less what rounding down gives up).
    private static func settledCard(_ window: OffscreenWindow, near offer: CGFloat) async throws -> CGFloat {
        var last: CGFloat = 0
        var stable = 0
        try await eventuallyOnMain("the table to fit \(offer) pt") {
            ListPerf.settle(window)
            let width = ListPerf.scrollView(in: window)?.frame.width ?? 0
            stable = width == last && abs(width - offer) <= 3 ? stable + 1 : 0
            last = width
            return stable >= 5
        }
        return last
    }

    /// Cells whose natural width passes the column cap, so every column shrinks with the window.
    private static func table(rows: Int) -> SHProseTable {
        func cell(_ row: Int, _ column: Int) -> AttributedString {
            AttributedString("row \(row) column \(column) " + String(repeating: "alpha beta gamma delta ", count: 6))
        }
        return SHProseTable(
            alignments: [.leading, .leading, .leading],
            header: ["Name", "Notes", "Owner"].map { AttributedString($0) },
            rows: (0..<rows).map { row in (0..<3).map { cell(row, $0) } },
            markdown: "")
    }
}

@MainActor
private struct TableHost: View {
    let table: SHProseTable

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SHProseTableView(table: table).equatable()
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

@MainActor @Observable
private final class TableModel {
    var table: SHProseTable
    init(_ table: SHProseTable) { self.table = table }
}

@MainActor
private struct GrowingTableHost: View {
    let model: TableModel

    var body: some View {
        TableHost(table: model.table)
    }
}
