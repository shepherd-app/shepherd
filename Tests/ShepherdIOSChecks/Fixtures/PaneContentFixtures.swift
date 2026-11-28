import Foundation
import UIKit
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

// What the UI flows (UIFlows/PaneContentFlows.swift) scroll and stream: a long diff with unchanged runs to open, and a terminal
// that keeps printing. Everything else the flows drive is an existing screen.
extension FixtureCatalog {
    static var paneContent: [FixtureScreen] {
        let ref = FixtureData.ref(FixtureData.preview)
        return [
            // The changes with a 600-line file first: its unchanged runs are folds, its hunks are far apart.
            FixtureScreen(name: "pane-changes-long", hosts: ReviewFixture.hosts(files: PaneContentFixture.longDiff + ReviewFixture.files),
                          routes: [.thread(ref), .review(.changes(ref, file: nil))],
                          prepare: { _ in await PaneContentFixture.filesLoaded() }),
            // The changes with Commit… to tap: the sheet on a phone, the popover on a pad.
            FixtureScreen(name: "pane-commit", hosts: CommitFixture.hosts(), routes: [.thread(ref), .review(.changes(ref, file: nil))],
                          prepare: { _ in await PaneContentFixture.filesLoaded() }),
            // The Terminal tab while the shell prints a line every 40 ms for 30 seconds.
            FixtureScreen(name: "pane-terminal-stream", hosts: TerminalFixture.hosts(), routes: [.thread(ref)],
                          prepare: { app in
                              await TerminalFixture.show(ref, in: app)
                              PaneContentFixture.stream(ref)
                          }),
        ]
    }
}

enum PaneContentFixture {
    /// One Swift file: a change every 60 lines or so, the lines between them unchanged.
    static let longDiff: [DiffFile] = {
        var lines: [String] = []
        var old = 1, new = 1
        for block in 0..<10 {
            for line in 0..<56 {
                lines.append("     let value\(block)_\(line) = compute(\(block), \(line)) // unchanged")
                old += 1; new += 1
            }
            lines.append("-    let changed\(block) = oldCall(\(block))")
            lines.append("+    let changed\(block) = newCall(\(block), strict: true)")
            lines.append("+    log(\"block \(block) uses newCall\")")
            old += 1; new += 2
        }
        let header = "@@ -1,\(old - 1) +1,\(new - 1) @@ struct Ledger {"
        let text = "diff --git a/Sources/Ledger/Ledger.swift b/Sources/Ledger/Ledger.swift\n--- a/Sources/Ledger/Ledger.swift\n+++ b/Sources/Ledger/Ledger.swift\n"
            + header + "\n" + lines.joined(separator: "\n") + "\n"
        return DiffFile.parse(text)
    }()

    @MainActor static func filesLoaded() async {
        let store = ReviewStores.shared.store(for: FixtureData.ref(FixtureData.preview))
        await ReviewFixture.loaded(store)
        await ChangesFixture.filesLoaded(store)
    }

    /// The shell's screen gets a new line every 40 ms once its view is up, for 30 seconds (the host's output arriving).
    @MainActor static func stream(_ ref: AgentRef) {
        let session = MobileTerminals.shared.session(host: ref.host, id: TerminalFixture.shellSession)
        Task { @MainActor in
            await FixtureWindows.wait("terminal surface mounted", seconds: 10) { session.surface?.window != nil }
            for number in 0..<750 {
                try? await Task.sleep(for: .milliseconds(40))
                guard let surface = session.surface else { continue }
                let level = number % 7 == 0 ? "\u{1B}[33mwarn\u{1B}[0m" : "\u{1B}[90minfo\u{1B}[0m"
                surface.feed(Data("\(level) request \(number) handled in \(number % 90 + 10) ms\r\n".utf8))
            }
        }
    }
}
