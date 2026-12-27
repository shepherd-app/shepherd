import Foundation
import Testing
@testable import ShepherdUI

/// The model controls' level scrub and their one bolt.
@Suite("Model settings components")
struct ModelSettingsComponentTests {
    @Test func meterUsesTheWholeTrackForEveryOfferedLevel() {
        #expect(SHMeterScrub.index(x: -5, width: 210, count: 7) == 0)
        #expect(SHMeterScrub.index(x: 29, width: 210, count: 7) == 0)
        #expect(SHMeterScrub.index(x: 30, width: 210, count: 7) == 1)
        #expect(SHMeterScrub.index(x: 105, width: 210, count: 7) == 3)
        #expect(SHMeterScrub.index(x: 210, width: 210, count: 7) == 6)
        #expect(SHMeterScrub.index(x: 230, width: 210, count: 3) == 2)
        #expect(SHMeterScrub.index(x: 80, width: 210, count: 1) == 0)
        #expect(SHMeterScrub.index(x: 0, width: 0, count: 3) == nil)
        #expect(SHMeterScrub.index(x: 0, width: 210, count: 0) == nil)
    }

    @Test func escapeCancelsTheWholeScrubButNotTheNextChoice() {
        var scrub = SHMeterScrub()
        let idle = scrub.cancel()
        #expect(!idle)
        scrub.move(to: "low")
        #expect(scrub.preview == "low")
        let cancelled = scrub.cancel()
        #expect(cancelled)
        scrub.move(to: "high")
        #expect(scrub.preview == nil)
        let ignored = scrub.finish(at: "max")
        #expect(ignored == nil)
        scrub.move(to: "minimal")
        let chosen = scrub.finish(at: "xhigh")
        #expect(chosen == "xhigh")
        #expect(scrub.preview == nil)
    }

    // MARK: One bolt

    /// Fast is a filled bolt, never the outline `bolt` an automation wears.
    @Test func theFastBoltIsFilled() {
        #expect(SHGlyph.fastBolt.symbolName == "bolt.fill")
    }

    /// Every bolt in the composer's components and the screens that draw its controls goes through
    /// `SHFastBolt`: no other file names the symbol, so the glyph, its weight and its colour
    /// cannot drift apart again.
    @Test func noOtherComposerFileDrawsItsOwnBolt() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let folders = ["Packages/ShepherdUI/Sources/ShepherdUI/Components/Composer", "Sources/ShepherdApp/Thread"]
        var files = try folders.flatMap { folder in
            try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent(folder), includingPropertiesForKeys: nil)
        }
        files.append(root.appendingPathComponent("Sources/ShepherdApp/NewThreadPage.swift"))
        let swift = files.filter { $0.pathExtension == "swift" && $0.lastPathComponent != "FastBolt.swift" }
        try #require(swift.count > 10, "the composer's files were found")
        for file in swift {
            let text = try String(contentsOf: file, encoding: .utf8)
            #expect(!text.contains("\"bolt"), "\(file.lastPathComponent) draws a bolt of its own")
        }
    }
}
