import Foundation
import Testing
@testable import ShepherdUI

/// The model-settings popover's keyboard walk, its segmented rows, and its one bolt.
@Suite("Model settings components")
struct ModelSettingsComponentTests {
    typealias Stop = SHModelSettingsStops.Stop

    // MARK: Keyboard

    /// ↑↓ visit every choice top to bottom: each model, All models…, each level, each speed.
    @Test func theArrowKeysVisitEveryChoiceTopToBottom() {
        let stops = SHModelSettingsStops(models: 2, thinking: 4, speeds: 2)
        #expect(stops.count == 9)
        let visited = (0..<stops.count).compactMap(stops.stop(at:))
        #expect(visited == [.model(0), .model(1), .allModels, .thinking(0), .thinking(1), .thinking(2), .thinking(3), .speed(0), .speed(1)])
        #expect(visited.map(stops.index(of:)) == Array(0..<9), "a stop and its index are each other's inverse")
        #expect(stops.stop(at: -1) == nil && stops.stop(at: 9) == nil)
    }

    /// A model with no thinking, or no raised tier, has no stops for them.
    @Test(arguments: [
        (1, 0, 0, [Stop.model(0), .allModels]),
        (1, 4, 0, [.model(0), .allModels, .thinking(0), .thinking(1), .thinking(2), .thinking(3)]),
        (0, 0, 2, [.allModels, .speed(0), .speed(1)]),
    ] as [(Int, Int, Int, [Stop])])
    func onlyWhatTheModelOffersHasAStop(models: Int, thinking: Int, speeds: Int, expected: [Stop]) {
        let stops = SHModelSettingsStops(models: models, thinking: thinking, speeds: speeds)
        #expect((0..<stops.count).compactMap(stops.stop(at:)) == expected)
    }

    /// ↑ at the top and ↓ at the bottom stay where they are.
    @Test(arguments: [(0, -1, 0), (0, 1, 1), (5, 1, 5), (4, 1, 5), (5, -1, 4), (9, 1, 5)] as [(Int, Int, Int)])
    func theArrowKeysStopAtTheEnds(from: Int, step: Int, to: Int) {
        #expect(SHModelSettingsStops(models: 1, thinking: 2, speeds: 2).moved(from, by: step) == to)
    }

    // MARK: Search

    private static let searchable = ["anthropic/claude-opus-4-5", "acme/muse-wonder-full-1.0", "openai/gpt-5"]
        .map { SHModelOption(id: $0, title: $0) }

    /// Ids join words with hyphens where people type spaces, so each word typed matches
    /// somewhere in the id, in any order, ignoring case.
    @Test(arguments: [("muse won", ["acme/muse-wonder-full-1.0"]), ("  muse   won ", ["acme/muse-wonder-full-1.0"]),
                      ("CLAUDE opus", ["anthropic/claude-opus-4-5"]), ("opus anthropic", ["anthropic/claude-opus-4-5"]),
                      ("muse-won", ["acme/muse-wonder-full-1.0"]), ("claude gpt", []),
                      ("", ["anthropic/claude-opus-4-5", "acme/muse-wonder-full-1.0", "openai/gpt-5"])])
    func aSearchMatchesEachWordTypedSomewhereInTheId(query: String, ids: [String]) {
        #expect(SHModelSearch.results(query: query, in: Self.searchable, current: nil).map(\.id) == ids)
    }

    /// The current model keeps its check in the results, whichever row it is.
    @Test func aSearchMarksTheCurrentModel() {
        let results = SHModelSearch.results(query: "muse won", in: Self.searchable, current: "acme/muse-wonder-full-1.0")
        #expect(results.map(\.isCurrent) == [true])
        #expect(SHModelSearch.results(query: "muse won", in: Self.searchable, current: "openai/gpt-5").map(\.isCurrent) == [false])
    }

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
        #expect(SHFastBolt.symbol == "bolt.fill")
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
