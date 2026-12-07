import AppKit
import Foundation
import ShepherdTestSupport
import ShepherdUI
import SwiftUI
import Testing
@testable import ShepherdApp

/// A Project task named in a reply is drawn as a chip: a box with a border and the task's status dot behind its title. #1031
/// and #1041: the chips were drawn by a `TextRenderer`, which in the Mac app drew no box and no dot, so each link read as bare
/// words; the builder tests and the preview renders still passed. This draws the paragraph in a real window, as the app does,
/// and counts what is on screen.
@Suite("Prose task chips draw", .serialized, .mainActorExclusive)
@MainActor
struct ProseTaskChipDrawingTests {
    static let url = "shepherd-project-task://p/t1"
    static let tasks = SHProseTaskLinks(links: [url: .init(title: "Library API draft", tone: .running)])

    struct Ink { var all = 0, colored = 0 }

    /// The pixels the paragraph draws that are not the window's background, and how many of those are strongly colored
    /// (a status dot; the words are gray).
    static func ink(dark: Bool, tasks: SHProseTaskLinks?) throws -> Ink {
        let size = CGSize(width: 480, height: 80)
        let window = OffscreenWindow(size: size, dark: dark)
        defer { window.close() }
        let text = SHProseInline.attributed("The [Library API draft](\(url)) waits on you.")
        window.show(SHAgentProse([.paragraph(text)])
            .environment(\.shProseTaskLinks, tasks)
            .padding(SH.Space.l)
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(Color.sh.bgWindow))
        ListPerf.settle(window)
        let host = window.host
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let background = try #require(bitmap.colorAt(x: bitmap.pixelsWide - 1, y: bitmap.pixelsHigh - 1)?.usingColorSpace(.sRGB))
        var ink = Ink()
        for x in 0..<bitmap.pixelsWide {
            for y in 0..<bitmap.pixelsHigh {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let channels = [color.redComponent, color.greenComponent, color.blueComponent]
                let differs = zip(channels, [background.redComponent, background.greenComponent, background.blueComponent])
                    .contains { abs($0 - $1) > 0.02 }
                guard differs else { continue }
                ink.all += 1
                if (channels.max() ?? 0) - (channels.min() ?? 0) > 0.25 { ink.colored += 1 }
            }
        }
        return ink
    }

    @Test(arguments: [false, true])
    func aTaskReferenceIsDrawnAsABoxWithItsStatusDot(dark: Bool) throws {
        let words = try Self.ink(dark: dark, tasks: nil)
        let chip = try Self.ink(dark: dark, tasks: Self.tasks)
        #expect(words.all > 0, "the paragraph's words are drawn")
        #expect(words.colored == 0, "outside a Project the reference is gray words")
        #expect(chip.colored >= 12, "the chip's status dot is drawn: \(chip.colored) colored pixels")
        #expect(chip.all >= words.all + 250, "the chip's box and border are drawn behind its title: \(chip.all) against \(words.all)")
    }
}
