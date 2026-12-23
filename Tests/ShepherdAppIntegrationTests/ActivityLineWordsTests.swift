import AppKit
import Foundation
import ShepherdTestSupport
import ShepherdUI
import SwiftUI
import Testing
@testable import ShepherdApp

/// An activity line's meta, beside a label that takes the room it needs (`SHActivityWords`): all
/// of a short one at every width its label leaves room for, a long one cut at its tail, and none
/// when what is left could not show a few characters of it (a letter cut in half is noise).
@Suite("Activity line meta", .serialized, .mainActorExclusive)
@MainActor
struct ActivityLineWordsTests {
    /// The pixels the line draws that are not the window's background.
    static func ink(label: String, meta: String, width: CGFloat, headline: SHActivityLine.Headline? = nil) throws -> Int {
        try drawn(label: label, meta: meta, width: width, headline: headline).count
    }

    /// Those pixels, and the first column that has any: the line's left edge.
    static func drawn(label: String, meta: String, width: CGFloat, headline: SHActivityLine.Headline?) throws -> (count: Int, left: Int) {
        let window = OffscreenWindow(size: CGSize(width: width, height: 60), dark: false)
        defer { window.close() }
        window.show(SHActivityLine(kind: .run, label: label, meta: meta, action: {}, headline: headline)
            .frame(width: width, height: 60, alignment: .leading)
            .background(Color.sh.bgWindow))
        ListPerf.settle(window)
        let host = window.host
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let background = try #require(bitmap.colorAt(x: bitmap.pixelsWide - 1, y: bitmap.pixelsHigh - 1)?.usingColorSpace(.sRGB))
        var count = 0
        var left = bitmap.pixelsWide
        for x in 0..<bitmap.pixelsWide {
            for y in 0..<bitmap.pixelsHigh {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if abs(color.redComponent - background.redComponent) > 0.05 || abs(color.greenComponent - background.greenComponent) > 0.05
                    || abs(color.blueComponent - background.blueComponent) > 0.05 {
                    count += 1
                    left = min(left, x)
                }
            }
        }
        return (count, left)
    }

    @Test func aShortMetaIsDrawnWheneverItsLabelLeavesRoomForIt() throws {
        let without = try Self.ink(label: "Ran 3 commands", meta: "", width: 400)
        let with = try Self.ink(label: "Ran 3 commands", meta: "13s", width: 400)
        #expect(with > without + 40, "13s is drawn beside the label: \(with) against \(without)")
    }

    /// A short headline keeps every part of its meta and starts where a long one does.
    @Test(arguments: [("Explored 1 file", nil), ("Edited outbox.go", SHCallDiff(added: 2, removed: 1))] as [(String, SHCallDiff?)])
    func aHeadlineKeepsItsDurationAndItsLeftEdge(label: String, diff: SHCallDiff?) throws {
        let meta = diff == nil ? "read 1" : ""
        let without = try Self.drawn(label: label, meta: "", width: 400, headline: .init(diff: diff, meta: meta))
        let with = try Self.drawn(label: label, meta: "", width: 400, headline: .init(diff: diff, meta: meta.isEmpty ? "2s" : meta + " · 2s"))
        let long = try Self.drawn(label: "Edited ToolPreview.swift", meta: "", width: 400, headline: .init(meta: "2 files · 2s"))
        #expect(with.count > without.count + 20, "2s is drawn: \(with.count) against \(without.count)")
        #expect(with.left == long.left && without.left == long.left, "one left edge: \(without.left), \(with.left), \(long.left)")
    }

    @Test func aMetaTooLongForTheLineIsCutAndStillDrawn() throws {
        let without = try Self.ink(label: "Ran a command", meta: "", width: 260)
        let with = try Self.ink(label: "Ran a command", meta: "swift test --filter ThreadFitTests --no-parallel --skip-build", width: 260)
        #expect(with > without + 100, "the cut meta is drawn: \(with) against \(without)")
    }

    @Test func aMetaThatWouldShowLessThanAFewCharactersIsNotDrawnAtAll() throws {
        let label = "Updated withdrawals-mobile-approve, withdrawals-desktop-approve and withdrawals-claims-details"
        let without = try Self.ink(label: label, meta: "", width: 300)
        let with = try Self.ink(label: label, meta: "edited", width: 300)
        #expect(with == without, "no sliver of the meta beside a label that fills the line: \(with) against \(without)")
    }

    /// A phase's headline whose label fills the line drops its lines changed too, rather than
    /// drawing "+304 −10" over the start of the label (the diff keeps its size whatever it is offered).
    @Test func aHeadlinesDiffWithNoRoomIsNotDrawnOverItsLabel() throws {
        let label = "Record responsiveness scope and usage per trial across every provider"
        let without = try Self.ink(label: label, meta: "", width: 300, headline: .init(meta: ""))
        let with = try Self.ink(label: label, meta: "", width: 300, headline: .init(diff: SHCallDiff(added: 304, removed: 10), meta: ""))
        #expect(with == without, "no lines changed drawn over a label that fills the line: \(with) against \(without)")
    }

    @Test func aHeadlinesDiffIsDrawnWhenItsLabelLeavesRoom() throws {
        let without = try Self.ink(label: "Record scope", meta: "", width: 400, headline: .init(meta: "2 files"))
        let with = try Self.ink(label: "Record scope", meta: "", width: 400, headline: .init(diff: SHCallDiff(added: 304, removed: 10), meta: "2 files"))
        #expect(with > without + 40, "+304 −10 is drawn beside the label: \(with) against \(without)")
    }
}
