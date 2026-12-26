import Foundation
import ShepherdTestSupport
import SwiftUI
import Testing
@testable import ShepherdUI

@Suite("Prose links", .mainActorExclusive)
@MainActor
struct ProseLinkTests {
    @Test func markdownFileLinkReachesTheOpenerAsAnAbsoluteFileURL() async throws {
        let root = try makeScratchDirectory("prose-links")
        let folder = root.appendingPathComponent("temporal", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("PLAN.md")
        try "# Plan".write(to: file, atomically: true, encoding: .utf8)
        let markdown = SHProseInline.styled("[temporal/PLAN.md](temporal/PLAN.md)")
        let link = try #require(markdown.runs.first?.link)
        #expect(link.scheme == nil) // The original handoff passed this URL straight to macOS.
        let web = try #require(URL(string: "https://example.com/plan"))
        let task = try #require(URL(string: "shepherd-project-task://project/task"))

        for dark in [false, true] {
            var opened: [URL] = []
            // Exercise the actual prose environment without launching an app or taking focus.
            let window = OffscreenWindow(size: CGSize(width: 400, height: 200), dark: dark,
                SHAgentProse<LinkProbe>([.paragraph(markdown), .code(LinkProbe.code(for: [link, web, task]), language: nil)])
                .environment(\.shProseFileRoot, root)
                .environment(\.shProseTaskLinks, SHProseTaskLinks(links: [:]))
                .environment(\.openURL, OpenURLAction { url in
                    opened.append(url)
                    return .handled
                }))
            defer { window.close() }
            try await eventuallyOnMain("prose links to reach the inherited opener") { opened.count == 3 }
            #expect(opened == [file, web, task])
            #expect(try String(contentsOf: opened[0], encoding: .utf8) == "# Plan")
        }
    }

    /// A remote image is a chip, and pressing it hands its address to the opener the prose inherits, through the router.
    @Test func aRemoteImageChipPressesThroughTheLinkRouter() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent]) {
            await completingScenario { try await Self.pressedImageChip() }
        }
        expectScenarioCompleted(result)
    }

    @MainActor private static func pressedImageChip() async throws {
        AccessibilityNode.enable()
        var opened: [URL] = []
        let window = OffscreenWindow(size: CGSize(width: 400, height: 200), dark: false,
            SHAgentProse([.image(SHProseImage(alt: "Build status", source: "https://ci.example.com/badge.png"))])
                .environment(\.openURL, OpenURLAction { url in
                    opened.append(url)
                    return .handled
                }))
        defer { window.close() }
        // A web image's chip names its host and path, where the redesign drops the alt text.
        try window.press("Image, ci.example.com/badge.png")
        try await eventuallyOnMain("the chip to reach the opener") { opened.count == 1 }
        #expect(opened.map(\.absoluteString) == ["https://ci.example.com/badge.png"])
    }

    /// A new opener above a prose view does not redraw what reads the action prose gives its links: the action is made once
    /// per prose view and the opener is only handed to it, so a streaming reply under a conversation that rebuilds its
    /// opener on every body redraws no link, image chip or task chip once the window has caught up. Run in its own process:
    /// SwiftUI's comparison of the environment is what is measured. From macOS 27: macOS 26 redraws a reader under a changing opener
    /// on every pull even when the test holds its action and no prose is involved (`redrawReport`'s control), so nothing here is ours there.
    @Test(.enabled(if: !ListPerf.beforeMacOS27, "macOS 26 redraws every reader of a changed environment"))
    func aNewOpenerAboveProseRedrawsNothingThatReadsItsLinkAction() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent]) {
            await completingScenario { try await Self.readerBesideChangingOpeners() }
        }
        expectScenarioCompleted(result)
    }

    @MainActor private static func readerBesideChangingOpeners() async throws {
        let ticks = OpenerTicks()
        SHRenderProbe.start()
        let window = OffscreenWindow(size: CGSize(width: 400, height: 200), dark: false, OpenerHost(ticks: ticks))
        defer {
            window.close()
            SHRenderProbe.stop()
        }
        ListPerf.settle(window)
        #expect(SHRenderProbe.count("prose.linkReader") >= 1, "the reader was drawn")
        // A new window draws a reader again for a while, until the run loop has caught up with it, and how long depends on how
        // busy the machine is; a reader of an action that is stable then draws nothing, one of a new action draws on every pull.
        let pulls = ReaderPulls()
        do {
            try await eventuallyOnMain("the reader to stop being drawn on every pull") { pulls.pull(window, ticks) == 5 }
        } catch let timeout as WaitTimeout {
            throw DiagnosedTimeout(what: timeout.what, report: try await redrawReport(window, ticks, pulls))
        }
    }

    /// Why the reader kept being drawn, on a machine we cannot reach: what SwiftUI says changed, whether prose gave it more than one
    /// action, and whether this macOS also redraws a reader of an action the test itself holds. If it does, the redraw is the
    /// system's; if it does not, look in the prose views.
    @MainActor private static func redrawReport(_ window: OffscreenWindow, _ ticks: OpenerTicks, _ pulls: ReaderPulls) async throws -> String {
        let prose = pulls.summary
        // SwiftUI prints what changed to stdout, which the failed check for the scenario's last line shows.
        ReaderPulls.explains = true
        for _ in 0..<3 { _ = pulls.pull(window, ticks) }
        ReaderPulls.explains = false
        fflush(nil)
        window.close() // So nothing but the control counts from here.

        let held = ReaderPulls()
        let heldTicks = OpenerTicks()
        let control = OffscreenWindow(size: CGSize(width: 400, height: 200), dark: false, HeldActionHost(ticks: heldTicks))
        defer { control.close() }
        var quiet = true
        do {
            try await eventuallyOnMain("the control to go quiet", timeout: .seconds(5)) { held.pull(control, heldTicks) == 5 }
        } catch is WaitTimeout {
            quiet = false
        }
        return """
            DIAGNOSTIC (failure only) \(ProcessInfo.processInfo.operatingSystemVersionString)
            under prose: \(prose)
            under an action the test holds: \(quiet ? "went quiet" : "never went quiet"), \(held.summary)
            """
    }
}

/// Pulls a window under a changing opener, and what its `LinkReader` did meanwhile.
@MainActor
private final class ReaderPulls {
    /// Has each `LinkReader` print what changed as it is drawn.
    static var explains = false
    /// The bytes of each different action a reader read since the last `init`.
    static var actions: Set<Data> = []

    private var drawn: Int
    private var quiet = 0
    private var count = 0
    private var redrawn = 0

    init() {
        drawn = SHRenderProbe.count("prose.linkReader")
        Self.actions = []
    }

    /// Changes the opener and draws; returns how many pulls in a row have drawn no reader.
    func pull(_ window: OffscreenWindow, _ ticks: OpenerTicks) -> Int {
        ticks.count += 1
        ListPerf.settle(window)
        let now = SHRenderProbe.count("prose.linkReader")
        count += 1
        redrawn += now == drawn ? 0 : 1
        quiet = now == drawn ? quiet + 1 : 0
        drawn = now
        return quiet
    }

    var summary: String { "drawn on \(redrawn) of \(count) pulls, reading \(Self.actions.count) action(s) told apart by their bytes" }
}

/// A host that hands prose a new opener on every body, as a Project conversation does, and prose that draws
/// the same blocks each time.
@MainActor @Observable
private final class OpenerTicks {
    var count = 0
}

private struct OpenerHost: View {
    let ticks: OpenerTicks

    var body: some View {
        let count = ticks.count
        SHAgentProse<LinkReader>([.paragraph(AttributedString("A link to follow.")), .code("", language: nil)])
        .environment(\.openURL, OpenURLAction { _ in
            _ = count
            return .handled
        })
    }
}

/// The same changing opener over a reader whose own action never changes, with no prose between them.
private struct HeldActionHost: View {
    let ticks: OpenerTicks
    @State private var held = OpenURLAction { _ in .handled }

    var body: some View {
        let count = ticks.count
        LinkReader(code: "", language: nil, writing: false).equatable()
            .environment(\.openURL, held)
            .environment(\.openURL, OpenURLAction { _ in
                _ = count
                return .handled
            })
    }
}

/// Reads the action prose gives its links, and counts how often it is drawn. Stands in for a fence.
private struct LinkReader: SHProseCode {
    @Environment(\.openURL) private var openURL

    init(code: String, language: String?, writing: Bool) {}

    nonisolated static func == (lhs: LinkReader, rhs: LinkReader) -> Bool { true }

    var body: some View {
        let _ = SHRenderProbe.tick("prose.linkReader")
        let _ = ReaderPulls.actions.insert(withUnsafeBytes(of: openURL) { Data($0) })
        let _ = ReaderPulls.explains ? Self._printChanges() : ()
        Color.clear.frame(width: 4, height: 4)
    }
}

/// Stands in for a fence: its code is the links to open, one per line, and it opens them through the opener it inherits when it appears.
private struct LinkProbe: SHProseCode {
    let urls: [URL]
    @Environment(\.openURL) private var openURL

    init(code: String, language: String?, writing: Bool) {
        urls = code.split(separator: "\n").compactMap { URL(string: String($0)) }
    }

    static func code(for urls: [URL]) -> String { urls.map(\.absoluteString).joined(separator: "\n") }

    nonisolated static func == (lhs: LinkProbe, rhs: LinkProbe) -> Bool { lhs.urls == rhs.urls }

    var body: some View {
        Color.clear.onAppear { for url in urls { openURL(url) } }
    }
}
