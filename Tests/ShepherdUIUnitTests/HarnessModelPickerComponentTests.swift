import Testing
@testable import ShepherdUI

/// The harness picker's list and keys: what ↑↓, ←/→ and ↩ step through.
@Suite("Harness model picker component")
struct HarnessModelPickerComponentTests {
    @Test func theListIsHeadersAndRowsThenTheSignInRow() {
        let sections = [
            SHHarnessModelSection(id: "pi|OpenAI", title: "OpenAI", rows: [SHHarnessModelRow(id: "openai/gpt-6", title: "gpt-6")]),
            SHHarnessModelSection(id: "pi|Empty", title: "Empty", rows: []),
            SHHarnessModelSection(id: "kestrel|OpenAI", title: "OpenAI", rows: [SHHarnessModelRow(id: "kestrel:openai/gpt-6", title: "gpt-6")]),
        ]
        let items = SHHarnessModelPicker.items(sections, signIn: "Sign in to another provider…")
        #expect(items.map(\.id) == ["#pi|OpenAI", "pi|OpenAI/openai/gpt-6", "#kestrel|OpenAI", "kestrel|OpenAI/kestrel:openai/gpt-6",
                                   SHHarnessModelPicker.signInID], "a section with no rows draws no header; ids stay unique")
        #expect(items.filter(\.selectable).count == 3, "headers are not stops")
        #expect(SHHarnessModelPicker.items(sections, signIn: nil).last?.id == "kestrel|OpenAI/kestrel:openai/gpt-6")
    }

    @Test func recentShowsTheSourceOnEachSelectableRow() {
        let sections = ["Pi", "Claude Code"].map { name in
            SHHarnessModelSection(id: name, title: name + " · Anthropic",
                                  rows: [SHHarnessModelRow(id: name + ":anthropic/opus", title: "opus")])
        }
        let list = SHHarnessModelPicker.items(sections, signIn: nil, recent: true)
        #expect(list.map(\.source) == ["Pi · Anthropic", "Claude Code · Anthropic"])
        #expect(list.filter(\.selectable).count == 2)
        #expect(Set(list.map(\.id)).count == 2)
    }

    @Test func signInFitsTheRailInsteadOfReservingAFullCatalog() {
        let height = SHHarnessPickerMetrics.preferredHeight(tabs: 4, rows: 0, empty: true, settings: 0, reset: false)
        #expect(height >= 4 * SHHarnessPickerMetrics.railItemHeight)
        #expect(height < SHHarnessPickerMetrics.bodyHeight)
        #expect(SHHarnessPickerMetrics.preferredHeight(tabs: 4, rows: 100, empty: false, settings: 2, reset: false)
                == SHHarnessPickerMetrics.bodyHeight)
    }

    /// A mark whose file is missing draws a chip in place of the harness's own logo.
    @MainActor @Test func everyNamedHarnessHasItsLogo() {
        #expect(SHHarnessLogo.names["antigravity"] != nil && SHHarnessLogo.names["codex"] != nil)
        #expect(Set(SHHarnessLogo.logos.keys) == Set(SHHarnessLogo.names.keys))
    }

    /// ←/→ step the rail or a segmented row, held at its ends.
    @Test func arrowsStepToTheNeighborHeldAtTheEnds() {
        let ids = ["recent", "harness:pi", "harness:kestrel"]
        #expect(SHHarnessModelPicker.neighbor(of: "harness:pi", in: ids, by: 1) == "harness:kestrel")
        #expect(SHHarnessModelPicker.neighbor(of: "harness:kestrel", in: ids, by: 1) == "harness:kestrel")
        #expect(SHHarnessModelPicker.neighbor(of: "recent", in: ids, by: -1) == "recent")
        #expect(SHHarnessModelPicker.neighbor(of: nil, in: ids, by: 1) == "recent")
        #expect(SHHarnessModelPicker.neighbor(of: "x", in: [], by: 1) == nil)
    }
}
