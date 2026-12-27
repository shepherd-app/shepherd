import AppKit
import Foundation
import ShepherdProtocol
import ShepherdRemote
import ShepherdTestSupport
import ShepherdUI
import SwiftUI
import Testing
@testable import ShepherdApp

/// The rest of what moves a thread's scroll view besides a send (`ThreadSendScrollTests`), read frame
/// by frame (`ScrollTrace`): opening a long thread, switching away and back, streaming under a
/// reader and under a thread that follows, the jump to the latest, the terminal panel, the composer
/// and the subagent tray changing the room, and the window's size. The thread is the app's own, in
/// the layout deck, over rows that differ in height (`ThreadTailFlowTests`).
///
/// They sample the real frames of a layout whose estimates move with timing, and hold on macOS 27's
/// stack (before it the thread anchors itself and strands differently, so they would only be
/// intermittent known issues there): skipped on CI, like the flows they extend.
@Suite("Thread scrolling, frame by frame", .serialized, .mainActorExclusive, .timingSensitive)
@MainActor
struct ThreadScrollAuditTests {
    typealias T = ThreadTailFlowTests
    typealias Fx = ThreadBlankScreenTests
    typealias S = ThreadSendScrollTests

    struct Case: Sendable, CustomTestStringConvertible {
        var size: CGSize
        var mix: T.Mix
        var testDescription: String { "\(Int(size.width))x\(Int(size.height)), \(mix.testDescription)" }
    }

    /// Rows of 3,000 pt, rows of 9,000, rows of tables, and rows of 150 KB of
    /// prose and of tables. The first three are laid out whole, as every reply of less than 128 KB of text is. The
    /// last two are the giant replies, drawn a chunk at a time with the last chunks laid out for real; the tables
    /// make the shortest chunks (about 600 pt), which the tall window and the panel closing can reveal more of
    /// than that tail covers. The hardest of each kind runs in both windows, the others in one.
    nonisolated static let cases = [T.Mix.giant, .hugeTables].flatMap { mix in T.sizes.map { Case(size: $0, mix: mix) } }
        + [Case(size: T.short, mix: .moderate), Case(size: T.short, mix: .tables), Case(size: T.tall, mix: .huge)]

    /// A running turn whose reply grows by `steps` chunks, with a tool call every third one.
    static func stream(_ deck: T.Deck, from first: Int = 0, steps: Int, tag: String) async throws {
        for k in first..<(first + steps) {
            await deck.publish(running: true, provisional: [Fx.streamingReply(1 + k % 8)]) {
                if k % 3 == 2 { $0.all.append(Fx.tool("\(tag)-t\(k)", "bash", ["command": "swift test"], output: "ok\nok", at: S.promptAt + Double(k) * 1000)) }
            }
            try await S.wait(deck, .milliseconds(100))
        }
    }

    /// Opens the thread with a trace running from its mount.
    static func opening(_ deck: T.Deck) async throws -> ScrollTrace {
        try await eventuallyOnMain("the thread's scroll view") { deck.scrollView != nil }
        let trace = try S.trace(deck)
        trace.mark("opening")
        try await deck.open()
        return trace
    }

    // MARK: Opening and switching


    /// A thread whose turn ran while it was hidden is on its tail when it is shown again.
    @Test(arguments: cases)
    func aThreadSwitchedAwayAndBackWhileFollowingIsOnItsTail(_ c: Case) async throws {
        try await T.withDeck(size: c.size, mix: c.mix, turns: 40, configure: S.likePi) { deck in
            try await deck.open()
            await deck.publish(running: true, provisional: []) { $0.all.append(Fx.user("flip-u", "Run the tests.", at: S.promptAt)) }
            try await S.wait(deck, .milliseconds(300))
            let trace = try S.trace(deck)
            defer { trace.stop() }
            trace.mark("hidden")
            deck.hide()
            try await S.wait(deck, .milliseconds(200))
            for k in 0..<4 {
                deck.host.provisional = [Fx.streamingReply(1 + k)]
                deck.host.all.append(Fx.tool("flip-t\(k)", "bash", ["command": "swift test"], output: "ok\nok", at: S.promptAt + Double(k) * 1000))
                deck.host.bump()
            }
            trace.mark("shown")
            deck.show()
            try await S.wait(deck, .milliseconds(1500))
            S.expectFollowed(trace, from: "shown", c.testDescription)
        }
    }

    /// A reader keeps their place through a switch away and back, and through the turn that streams
    /// under them: nothing moves a view the reader left.
    @Test(arguments: T.sizes)
    func aReaderKeepsTheirPlaceThroughASwitchAndAStreamingTurn(size: CGSize) async throws {
        try await T.withDeck(size: size, turns: 40, configure: S.likePi) { deck in
            try await deck.open()
            await deck.publish(running: true, provisional: []) { $0.all.append(Fx.user("rd-u", "Run the tests.", at: S.promptAt)) }
            try await S.wait(deck, .milliseconds(200))
            for _ in 0..<3 {
                deck.command(.previousTurn)
                try await S.wait(deck, .milliseconds(300))
            }
            let place = try await S.readersPlace(deck)
            let trace = try S.trace(deck)
            defer { trace.stop() }
            trace.mark("switch")
            deck.hide()
            try await S.wait(deck, .milliseconds(300))
            deck.show()
            try await S.wait(deck, .milliseconds(600))
            #expect(abs(try #require(deck.reading).offset - place) <= 4, "switching away and back moved the reader from \(Int(place)) to \(Int(deck.reading?.offset ?? 0))")
            trace.mark("streaming")
            try await Self.stream(deck, steps: 10, tag: "rd")
            await deck.publish(running: false, provisional: []) {
                $0.turnChanges = [Fx.recorded(promptAt: S.promptAt)]
                $0.all.append(Fx.reply("rd-a", Fx.prose(3, 5) + "\n\n" + Fx.code(5), at: S.promptAt + 60_000))
            }
            try await S.wait(deck, .milliseconds(800))
            #expect(abs(try #require(deck.reading).offset - place) <= 4, "the turn streaming moved the reader from \(Int(place)) to \(Int(deck.reading?.offset ?? 0))")
        }
    }

    /// Growth under a thread that follows its tail is followed, a chunk at a time and as a finished turn
    /// lands with its card.
    @Test(arguments: cases)
    func aStreamingTurnIsFollowedFromChunkToChunk(_ c: Case) async throws {
        try await T.withDeck(size: c.size, mix: c.mix, turns: 40, configure: S.likePi) { deck in
            try await deck.open()
            await deck.publish(running: true, provisional: []) { $0.all.append(Fx.user("st-u", "Run the tests.", at: S.promptAt)) }
            try await S.wait(deck, .milliseconds(200))
            let trace = try S.trace(deck)
            defer { trace.stop() }
            trace.mark("streaming")
            try await Self.stream(deck, steps: 12, tag: "st")
            await deck.publish(running: false, provisional: []) {
                $0.turnChanges = [Fx.recorded(promptAt: S.promptAt)]
                $0.all.append(Fx.reply("st-a", Fx.prose(3, 5) + "\n\n" + Fx.code(5), at: S.promptAt + 60_000))
            }
            try await S.wait(deck, .milliseconds(1000))
            S.expectFollowed(trace, from: "streaming", c.testDescription)
        }
    }


    // MARK: The room around the thread changing




}
