import Foundation
import Testing
import ShepherdProtocol
@testable import ShepherdRemote

@Suite("Turns and turn items")
struct TurnTests {
    typealias F = Fixture

    @Test func consecutiveNonUserMessagesFormOneAgentTurn() {
        let user = F.user(id: "u1"), prose = F.assistant("Doing it.", id: "p"), read = F.tool("read", id: "r")
        let turns = nativeTurns([user, prose, read, F.user(id: "u2")])
        #expect(turns.map(\.isUser) == [true, false, true])
        #expect(turns.map(\.id) == ["u1", "u1/reply", "u2"], "a user turn is its first entry; a reply is the turn it answers")
        #expect(turns[1].messages == [prose, read])
    }

    @Test func aReplyKeepsItsIdentityWhenPiPersistsIt() {
        let live = nativeTurns([F.user(id: "u1"), F.assistant("streaming", id: "provisional:assistant:1")])
        let saved = nativeTurns([F.user(id: "u1"), F.assistant("streaming", id: "entry-7")])
        #expect(live.map(\.id) == saved.map(\.id))
    }

    @Test func aSavedPromptKeepsTheIdentityOfTheEchoItReplaced() {
        let turns = nativeTurns([F.user(id: "saved"), F.assistant("reply")], aliases: ["saved": "pending:1"])
        #expect(turns.map(\.id) == ["pending:1", "pending:1/reply"])
    }

    @Test func aReplyAtTheStartOfAPagedHistoryIsItsFirstEntry() {
        #expect(nativeTurns([F.assistant("tail of an older turn", id: "a0"), F.user(id: "u")]).map(\.id) == ["a0", "u"])
    }

    @Test func consecutiveUserMessagesShareATurn() {
        #expect(nativeTurns([F.user(), F.user()]).count == 1)
    }

    /// Real sessions carry pi system entries and blank assistant messages; neither is readable.
    @Test func systemEntriesAndBlankMessagesAreDropped() {
        let turns = nativeTurns([
            F.message("system", "prompt update"), F.user(id: "u"),
            F.assistant("", id: "blank"), F.assistant("   \n", id: "space"), F.assistant("Done.", id: "r"),
        ])
        #expect(turns.map(\.isUser) == [true, false])
        #expect(turns[1].messages.map(\.entryID) == ["r"])
    }

    @Test func anEmptyUserMessageStillOpensATurn() {
        #expect(nativeTurns([F.user("", id: "u0"), F.assistant("hi")]).count == 2)
    }

    @Test func blankMessagesWithSomethingToShowAreKept() {
        let image = NativeThreadMessage(entryID: "i", role: "user", blocks: [NativeThreadBlock(kind: .unsupportedImage, text: "")])
        let truncated = NativeThreadMessage(entryID: "t", role: "assistant", blocks: [], truncated: true)
        let failed = NativeThreadMessage(entryID: "e", role: "assistant", blocks: [], status: "error")
        let toolless = NativeThreadMessage(entryID: "tr", role: "toolResult", blocks: [])
        let turns = nativeTurns([F.user(id: "u"), truncated, failed, toolless, image])
        #expect(turns.flatMap(\.messages).map(\.entryID) == ["u", "t", "e", "tr", "i"])
    }

    @Test func touchedPathsAreTheCurrentTurnsEditsAndWritesWhileRunning() {
        let messages = [
            F.tool("edit", args: #"{"path":"old.swift"}"#), F.user(),
            F.tool("edit", args: #"{"path":"/repo/a.swift"}"#, status: "running"),
            F.tool("write", args: #"{"path":"b.swift","content":"x"}"#),
            F.tool("read", args: #"{"path":"c.swift"}"#),
            F.tool("edit", args: #"{"path":""}"#), F.tool("edit", args: "not json"),
        ]
        #expect(nativeTouchedPaths(messages, running: true) == ["/repo/a.swift", "b.swift"])
        #expect(nativeTouchedPaths(messages, running: false).isEmpty)
    }

    @Test func withoutAUserMessageTheWholeHistoryIsTheTurn() {
        #expect(nativeTouchedPaths([F.tool("write", args: #"{"path":"x"}"#)], running: true) == ["x"])
    }

    // MARK: Steers and the queue

    static func steered(_ text: String, id: String) -> NativeThreadMessage {
        var message = Fixture.user(text, id: id)
        message.origin = .steered
        return message
    }

    /// A steer stays in the reply it steered, where pi read it: the reply keeps its identity,
    /// one footer, and one changes card.
    @Test func aSteerStaysInsideTheReplyItSteered() {
        let read = F.tool("read", id: "r"), steer = Self.steered("use tables", id: "s"), after = F.assistant("Switching.", id: "a")
        let turns = nativeTurns([F.user(id: "u"), read, steer, after, F.user(id: "u2")])
        #expect(turns.map(\.id) == ["u", "u/reply", "u2"])
        #expect(turns[1].messages == [read, steer, after])
    }

    /// Only the host's mark makes a steer: a tool can end pi's run by itself, so a prompt after
    /// a tool result is still a new turn.
    @Test func aUserMessageAfterAToolResultIsANewTurnUnlessMarkedSteered() {
        #expect(nativeTurns([F.user(id: "u"), F.tool("read"), F.user(id: "u2")]).map(\.id) == ["u", "u/reply", "u2"])
        #expect(nativeTurns([Self.steered("x", id: "s"), F.assistant("hi")]).map(\.isUser) == [true, false],
                "with no reply above it, a steer opens a turn")
    }

    @Test func aSteerDoesNotStartANewTurnForTouchedPaths() {
        let messages = [F.user(), F.tool("edit", args: #"{"path":"a.swift"}"#), Self.steered("go on", id: "s"),
                        F.tool("write", args: #"{"path":"b.swift","content":"x"}"#)]
        #expect(nativeTouchedPaths(messages, running: true) == ["a.swift", "b.swift"])
    }

    /// A delivery from the queue shows one bubble per queued message, each at the time it was
    /// sent; a message sent straight to pi is one bubble at pi's time.
    @Test func aQueueDeliveryShowsEachPartAsItsOwnBubble() {
        var delivered = F.user("one\n\ntwo", id: "u")
        delivered.timestamp = 30
        delivered.origin = .queue(parts: [NativeQueuePart(text: "one", sentAt: 10), NativeQueuePart(text: "two", sentAt: 20, images: 1)])
        let turn = nativeTurns([delivered])[0]
        #expect(turn.fromQueue == 2)
        #expect(turn.bubbles == [
            NativeUserBubble(id: "u/0", text: "one", sentAt: 10, images: 0, pending: false),
            NativeUserBubble(id: "u/1", text: "two", sentAt: 20, images: 1, pending: false),
        ])
        var direct = F.user("hi", id: "d")
        direct.timestamp = 5
        let plain = nativeTurns([direct])[0]
        #expect(plain.fromQueue == nil)
        #expect(plain.bubbles == [NativeUserBubble(id: "d", text: "hi", sentAt: 5, images: 0, pending: false)])
        #expect(nativeTurns([F.user(id: "u0"), F.assistant("r")])[1].bubbles.isEmpty, "a reply has none")
    }

    // MARK: Images the host names

    static func named(_ id: String) -> NativeThreadBlock {
        NativeThreadBlock(kind: .unsupportedImage, text: "[Image unavailable in native thread]", imageID: id, mimeType: "image/png", width: 1170,
                          height: 2532, byteCount: 1_400_000)
    }

    /// A sent message whose every image the host names carries them on its bubble, in order, beside the count.
    @Test func aSentMessageCarriesItsNamedImagesInOrder() {
        var user = F.user("two screenshots", id: "u")
        user.blocks += [Self.named("u|0|aaaaaaaaaaaaaaaa"), Self.named("u|1|bbbbbbbbbbbbbbbb")]
        let bubble = nativeTurns([user])[0].bubbles[0]
        #expect(bubble.images == 2 && bubble.imageRefs.map(\.id) == ["u|0|aaaaaaaaaaaaaaaa", "u|1|bbbbbbbbbbbbbbbb"])
    }

    /// An older host, or an image the host will not serve, leaves the chip: the count, no thumbnails. A message with
    /// one image named and one not shows the chips for both rather than half the pictures.
    @Test func anImageTheHostDoesNotNameStaysAChip() {
        var old = F.user("see", id: "o")
        old.blocks.append(NativeThreadBlock(kind: .unsupportedImage, text: ""))
        #expect(nativeTurns([old])[0].bubbles[0].images == 1 && nativeTurns([old])[0].bubbles[0].imageRefs.isEmpty)
        var mixed = F.user("see", id: "m")
        mixed.blocks += [Self.named("m|0|aaaaaaaaaaaaaaaa"), NativeThreadBlock(kind: .unsupportedImage, text: "")]
        let bubble = nativeTurns([mixed])[0].bubbles[0]
        #expect(bubble.images == 2 && bubble.imageRefs.isEmpty)
    }

    /// A queue delivery gives each part the images it carried: the message's images in order, split by each part's count.
    @Test func aQueueDeliverySplitsItsImagesAcrossItsParts() {
        var delivered = F.user("one\n\ntwo", id: "q")
        delivered.blocks += [Self.named("q|0|aaaaaaaaaaaaaaaa"), Self.named("q|1|bbbbbbbbbbbbbbbb"), Self.named("q|2|cccccccccccccccc")]
        delivered.origin = .queue(parts: [NativeQueuePart(text: "one", sentAt: 1, images: 1), NativeQueuePart(text: "two", sentAt: 2, images: 2)])
        let bubbles = nativeTurns([delivered])[0].bubbles
        #expect(bubbles.map { $0.imageRefs.map(\.id) } == [["q|0|aaaaaaaaaaaaaaaa"], ["q|1|bbbbbbbbbbbbbbbb", "q|2|cccccccccccccccc"]])
        delivered.blocks.removeLast()
        #expect(nativeTurns([delivered])[0].bubbles.allSatisfy { $0.imageRefs.isEmpty }, "the counts do not add up: no guessing")
    }

    /// What the agent made, and what a tool returned, is one `images` item where it happened; an image the host does not name is
    /// the quiet note it always was.
    @Test func anAgentsAndAToolsImagesAreItemsAndAnUnnamedOneIsANote() {
        var reply = F.assistant("Here.")
        reply.blocks.append(Self.named("a|0|aaaaaaaaaaaaaaaa"))
        var result = F.tool("chart", args: "{}")
        result.blocks = [Self.named("t|0|bbbbbbbbbbbbbbbb"), Self.named("t|1|cccccccccccccccc")]
        var unnamed = F.assistant("")
        unnamed.blocks = [NativeThreadBlock(kind: .unsupportedImage, text: "")]
        let items = nativeTurnPresentation([reply, result, unnamed], live: false).items
        let kinds = items.map { item -> String in
            switch item {
            case .images(_, let images): "images:\(images.count)"
            case .note(_, let text): "note:" + text
            case .prose: "prose"
            default: "other"
            }
        }
        #expect(kinds.filter { $0.hasPrefix("images") } == ["images:1", "images:2"], "\(kinds)")
        #expect(kinds.contains("note:Image attached"))
    }

    /// Pictures a tool returned stand under the call that returned them, before the next call: the line stops there, and nothing
    /// is gathered to the end of the stretch.
    @Test func aToolsImagesStandUnderItsOwnCall() {
        var first = F.tool("board_render", args: #"{"path":"A.dc.html"}"#, id: "e-1", callID: "1")
        first.blocks = [Self.named("t|0|aaaaaaaaaaaaaaaa")]
        var second = F.tool("board_render", args: #"{"path":"B.dc.html"}"#, id: "e-2", callID: "2")
        second.blocks = [Self.named("t|1|bbbbbbbbbbbbbbbb")]
        let items = nativeTurnPresentation([first, second, F.tool("design_check", args: "{}", id: "e-3", callID: "3"), F.assistant("Drawn.")],
                                           live: false).items
        let kinds = items.map { item -> String in
            switch item {
            case .activity(_, let bursts): "lines:" + bursts.map { "\($0.calls.count)" }.joined(separator: "+")
            case .images(_, let images): "images:\(images.count)"
            case .prose: "prose"
            default: "other"
            }
        }
        #expect(kinds == ["lines:1", "images:1", "lines:1", "images:1", "lines:1", "prose"])
    }

    /// A long live turn (a computer-use run: a screenshot after each click) reads in the order it happened: thinking, words, each call
    /// with its own pictures under it, the thinking before the next call folded into that call's line, and the call still running last.
    @Test func aLiveTurnWithPicturesFollowsTheSessionsOrder() {
        func shot(_ id: String, _ name: String) -> NativeThreadMessage {
            var result = F.tool("computer_use", args: #"{"action":"click"}"#, id: "e-\(id)", callID: id)
            result.blocks = [Self.named(name)]
            return result
        }
        var thought = F.assistant("", thinking: "Where is the button?")
        thought.thinkingSeconds = 12
        var second = F.assistant("", thinking: "It moved.")
        second.thinkingSeconds = 9
        let running = F.tool("bash", args: #"{"command":"sleep 6"}"#, status: "running", id: "e-run", callID: "run")
        let messages = [thought, F.assistant("Opening it to see what it is."), shot("1", "t|0|aaaaaaaaaaaaaaaa"), second,
                        shot("2", "t|1|bbbbbbbbbbbbbbbb"), shot("3", "t|2|cccccccccccccccc"), running]
        let items = nativeTurnPresentation(messages, live: true).items
        let kinds = items.map { item -> String in
            switch item {
            case .thinking(_, _, _, _, let live, _): live ? "live-thinking" : "thinking"
            case .activity(_, let bursts): "lines:" + bursts.map { "\($0.state == .running ? "running" : String($0.calls.count))" }.joined(separator: "+")
            case .images(_, let images): "images:\(images.count)"
            case .prose: "prose"
            default: "other"
            }
        }
        #expect(kinds == ["thinking", "prose", "lines:1", "images:1", "lines:1", "images:1", "lines:1", "images:1", "lines:running"], "\(kinds)")
        guard case .activity(_, let second) = items[4] else { Issue.record("no second line"); return }
        #expect(second.flatMap(\.thoughts).map(\.text) == ["It moved."])
    }

    @Test func computerUseScreenshotsStayWithRepeatedActionsAcrossReplay() throws {
        func shot(_ id: String, _ tool: String, _ imageID: String) -> NativeThreadMessage {
            var result = F.tool(tool, args: #"{"app":"Safari"}"#, id: "entry-\(id)", callID: id)
            result.blocks = [Self.named(imageID)]
            return result
        }
        let messages = [shot("1", "get_window_state", "shot-1"), shot("2", "click", "shot-2"),
                        shot("3", "get_window_state", "shot-3"), F.assistant("Done.", id: "reply")]

        func check(_ messages: [NativeThreadMessage]) throws {
            let presentation = nativeTurnPresentation(messages, live: false)
            let activity = try #require(presentation.items.compactMap { item -> [NativeActivityBurst]? in
                if case .activity(_, let bursts) = item { bursts } else { nil }
            }.flatMap { $0 }.first)
            #expect(activity.calls.map(\.toolCallID) == ["1", "2", "3"])
            #expect(activity.calls.map { $0.observationImages.map(\.id) } == [["shot-1"], ["shot-2"], ["shot-3"]])
            #expect(presentation.items.filter { if case .images = $0 { true } else { false } }.isEmpty,
                    "computer-use screenshots belong to their activity calls")
        }

        try check(messages)
        let reopened = try JSONDecoder().decode([NativeThreadMessage].self, from: JSONEncoder().encode(messages))
        try check(reopened)
    }

    // MARK: The neutral count (ThreadImagesSent, ThreadImagesReceived)
}
