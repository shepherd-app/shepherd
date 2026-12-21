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
