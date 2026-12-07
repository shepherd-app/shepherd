import AppKit
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdTestSupport
import ShepherdUI
import SwiftUI
import Testing
@testable import ShepherdApp

/// The Changes pane in motion, recorded from off-screen windows (`MotionProbe`): folds and
/// comments ease open and shut (a big file, or one read under its pinned header, folds at once),
/// one side's diff cross-fades into the other's, a reload of the same side lands at once,
/// ticking a file viewed pops its check, and keyboard navigation lands at once where a click
/// scrolls.
@Suite("Review motion", .mainActorExclusive, .timingSensitive)
@MainActor
struct ReviewMotionTests {
    private static let size = CGSize(width: 600, height: 500)
    /// The diff below the pane's toolbar (44pt), compare row (32pt) and file strip (38pt), from
    /// its first file header down.
    private static let diff = CGRect(x: 0, y: 114, width: 600, height: 300)
    /// A column clear of the code, where unchanged lines draw nothing.
    private static let margin = CGRect(x: 560, y: diff.minY, width: 1, height: diff.height)

    /// A modified file of `count` lines, alternating added and unchanged so that no run folds:
    /// one row per line under its hunk header. Each file's code names the file.
    private static func file(_ name: String, lines count: Int) -> DiffFile {
        let stem = name.split(separator: ".").first.map(String.init) ?? name
        let lines = (0..<count).map { index in
            DiffLine(kind: index.isMultiple(of: 2) ? .added : .context, text: "let \(stem)Value\(index) = compute(\(index))",
                     oldLine: index.isMultiple(of: 2) ? nil : index, newLine: index + 1, id: index)
        }
        return DiffFile(oldPath: name, newPath: name, displayPath: name, isNew: false, isDeleted: false, isRenamed: false, isBinary: false,
                        hunks: [DiffHunk(header: "@@ -1,\(count) +1,\(count) @@", lines: lines)])
    }

    private static func pane(_ files: [DiffFile], reduceMotion: Bool = false) -> (ReviewPaneModel, OffscreenWindow) {
        let session = ReviewSession(agentID: AgentID(), paneID: PaneID(), cwd: "/tmp/repo", reference: nil, files: files)
        let model = ReviewPaneModel(session: session, actions: ReviewActions(setPullRequest: { _ in }, requestChanges: {}, commit: {}, close: {}))
        let window = OffscreenWindow(size: size, dark: false,
                                     ReviewPaneContent(model: model).environment(\._accessibilityReduceMotion, reduceMotion))
        return (model, window)
    }

    // MARK: Folds


    /// Rule 3 of the motion pass: past `ReviewPaneModel.easedRowLimit` rows the diff changes at
    /// once, and only the chevron turns.
    @Test func aBigFileFoldsAtOnceWhileItsChevronStillTurns() async {
        let (model, window) = Self.pane([Self.file("big.txt", lines: ReviewPaneModel.easedRowLimit + 10), Self.file("b.txt", lines: 6)])
        defer { window.close() }
        let recording = await MotionProbe.record(window, region: Self.diff) { model.toggleFolded("big.txt") }

        #expect(recording.settled.firstRow(differingFrom: recording.before) != nil, "the file folds")
        #expect(!recording.inBetween.isEmpty, "the chevron turns")
        let moving = recording.inBetween.compactMap { $0.lastColumn(differingFrom: recording.settled) }
        #expect(moving.allSatisfy { $0 < Int(SHDiffMetrics.numberWidth) }, "only the chevron moves: columns up to \(moving.max() ?? -1)")
    }


    /// Folding the file being read, under its pinned header, moves the diff under the reader
    /// (the next files take the folded rows' place): easing that only shows blank gaps and
    /// fading rows, so it lands at once, and only the chevron may turn.
    @Test func foldingAFileReadUnderItsPinnedHeaderLandsAtOnce() async throws {
        let (model, window) = Self.pane((0..<5).map { Self.file("f\($0).txt", lines: 16) })
        defer { window.close() }
        let scroll = try #require(Self.diffScroll(window))
        // Into the middle of the third file, its header pinned over its rows.
        scroll.contentView.scroll(to: NSPoint(x: 0, y: (scroll.documentView?.frame.height ?? 0) * 0.45))
        scroll.reflectScrolledClipView(scroll.contentView)
        _ = await MotionProbe.record(window, region: Self.diff, timeout: 0.5) {}

        let recording = await MotionProbe.record(window, region: Self.diff) { model.toggleFolded("f2.txt") }

        #expect(recording.settled.firstRow(differingFrom: recording.before) != nil, "the file folds")
        let moving = recording.inBetween.compactMap { $0.lastColumn(differingFrom: recording.settled) }
        #expect(moving.allSatisfy { $0 < Int(SHDiffMetrics.numberWidth) }, "only the chevron moves: columns up to \(moving.max() ?? -1)")
    }

    private static func diffScroll(_ window: OffscreenWindow) -> NSScrollView? {
        func all(_ view: NSView) -> [NSScrollView] { (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(all) }
        return all(window.host).max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }
    }

    // MARK: Local | PR


    /// A reload of the same side (here after a Revert) lands at once in the diff: easing its
    /// sections under a pinned header mid-scroll opens blank gaps.
    @Test func aRevertedFileLeavesTheDiffAtOnce() async {
        let files = [Self.file("a.txt", lines: 4), Self.file("b.txt", lines: 4), Self.file("c.txt", lines: 4)]
        let (model, window) = Self.pane(files)
        defer { window.close() }

        let diff = await MotionProbe.record(window, region: Self.diff, timeout: 1) { model.session.files = files.filter { $0.id != "a.txt" } }
        #expect(diff.settled.firstRow(differingFrom: diff.before) != nil, "the file leaves")
        #expect(diff.inBetween.isEmpty, "the diff lands at once")
    }

    // MARK: Beside the thread

    /// Motion the pane starts as it opens (its strip revealing the first file) must not carry
    /// the thread's own first layout with it: the thread opens at its tail.
    @Test func aReviewOpeningBesideTheThreadLeavesTheThreadAtItsTail() async throws {
        let answer = Array(repeating: "A paragraph long enough to wrap onto a second line in a narrow thread column.", count: 3)
            .joined(separator: "\n\n")
        let messages = (0..<12).map { index in
            NativeThreadMessage(entryID: "m\(index)", role: index.isMultiple(of: 2) ? "user" : "assistant",
                                blocks: [NativeThreadBlock(kind: .text, text: index.isMultiple(of: 2) ? "Question \(index)" : answer)])
        }
        let snapshot = NativeThreadSnapshot(piSessionID: "s", generation: "g", revision: 1, running: false, supportedActions: ["send"],
                                            dialogsSupported: true, dialogs: [], messages: messages, provisional: [], clipped: false)
        let store = NativeThreadStore()
        let request: NativeThreadStore.Request = { _ in .snapshot(value: snapshot) }
        let session = ReviewSession(agentID: AgentID(), paneID: PaneID(), cwd: "/tmp/repo", reference: nil,
                                    files: [Self.file("a.txt", lines: 4), Self.file("b.txt", lines: 4)])
        let actions = ReviewActions(setPullRequest: { _ in }, requestChanges: {}, commit: {}, close: {})
        let window = OffscreenWindow(size: CGSize(width: ShellLayout.paneDockThreshold, height: 700), dark: false,
                                     RightPaneSplit(state: RightPaneState(), showPane: true) {
                                         ThreadView(store: store, active: true, isFocused: false, request: request, commandKey: "review")
                                     } pane: {
                                         ReviewPane(session: session, actions: actions)
                                     })
        defer {
            store.stop()
            window.close()
        }
        func scroll() -> NSScrollView? {
            func all(_ view: NSView) -> [NSScrollView] { (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(all) }
            // The thread's scroll view: the leftmost of the tall ones.
            return all(window.host).filter { $0.frame.height > 300 }.min { $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX }
        }
        try await eventuallyOnMain("the thread to load") { store.ready }
        let thread = try #require(scroll())
        var last = CGFloat.infinity, still = 0
        try await eventuallyOnMain("the thread to come to rest", poll: .milliseconds(30)) {
            window.layout()
            let clip = thread.contentView
            let now = (thread.documentView?.bounds.height ?? 0) - (clip.bounds.origin.y + clip.bounds.height - thread.contentInsets.bottom)
            still = abs(now - last) < 0.5 ? still + 1 : 0
            last = now
            return still >= 10
        }
        #expect((thread.documentView?.bounds.height ?? 0) > thread.frame.height, "the thread scrolls")
        #expect(abs(last) < 2, "the thread rests at its tail: \(last) from it")
    }

    // MARK: Viewed


    // MARK: Navigation


    /// The file rows, under the toolbar and the compare row.
    private static let strip = CGRect(x: 0, y: 76, width: size.width, height: 120)

}
