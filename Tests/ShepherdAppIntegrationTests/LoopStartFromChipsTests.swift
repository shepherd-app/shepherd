import AppKit
import ShepherdCore
import ShepherdUI
@testable import ShepherdApp
import SwiftUI
import Testing
import ShepherdTestSupport

/// New loop's Start from chips: a chip keeps its words on one line however narrow its row, and
/// the chips flow onto the next line rather than squeeze ("Performan / ce").
@Suite("Loop Start from chips", .mainActorExclusive)
@MainActor
struct LoopStartFromChipsTests {
    private func height<V: View>(_ view: V, width: CGFloat? = nil) -> CGFloat {
        NSHostingView(rootView: view.frame(width: width)).fittingSize.height
    }

    @Test func aChipNeverBreaksAWord() {
        let chip = LoopStartFromChips.chip("Performance", on: false) {}
        let line = height(chip)
        #expect(line > 0)
        #expect(abs(height(chip, width: 40) - line) < 1, "a narrow row keeps the chip on one line")
    }

    @Test func chipsFlowOntoTheNextLine() {
        let chip = height(LoopStartFromChips.chip("Performance", on: false) {})
        let chips = LoopStartFromChips(chosen: "blank") { _ in }
        #expect(abs(height(chips, width: 2000) - chip) < 1, "a wide row holds every chip on one line")
        #expect(height(chips, width: 240) > chip * 2, "a narrow row moves the chips that don't fit to the next lines")
    }
}
