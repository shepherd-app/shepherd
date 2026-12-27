import CoreGraphics
import Foundation
import ShepherdProtocol
import ShepherdRemote
import Testing
@testable import ShepherdApp

/// What a question's full screen picture holds (AskFullMac): which option is looked at, which drawing of it, and
/// that it closes once.
@Suite("Question full screen")
@MainActor
struct QuestionFullScreenTests {
    static func image(_ width: Int) -> CGImage {
        CGContext(data: nil, width: width, height: 10, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
    }

    /// Three options, each with a drawn picture 16 wide already in the dock.
    static func state(fetch: @escaping (NativeQuestionOption) async -> CGImage? = { _ in nil },
                      closed: @escaping () -> Void = {}) -> QuestionFullScreenState {
        let held = NativeQuestionPictures()
        let drawn = (1...3).map { number in
            var picture = NativeQuestionPicture(option: number, imageID: "q:d|\(number)", width: 16, height: 10)
            picture.previewToken = UUID()
            held.hold("q:d|\(number)", image(16))
            return picture
        }
        let dialog = NativeThreadDialog(id: "d", kind: .input, title: "Which?", options: ["A", "B", "C"], pictures: drawn)
        return QuestionFullScreenState(prompt: NativeQuestionPrompt(dialog: dialog), pictures: held, looking: 2, picked: 2,
                                       fetch: fetch, pick: nil, closed: closed)
    }

    @Test func theDocksDrawingShowsAtOnceAndTheSharperOneReplacesIt() async {
        let sharp = Self.image(64)
        let state = Self.state(fetch: { _ in sharp })
        #expect(state.image?.width == 16)
        await state.loadPreview()
        #expect(state.image?.width == 64)
    }

    @Test func aHostWithNoSharperDrawingLeavesTheDocks() async {
        let state = Self.state()
        await state.loadPreview()
        #expect(state.image?.width == 16)
    }

    /// Another option is only looked at: the pick stays, it opens whole, and the sharper drawing of the last is let go.
    @Test func lookingAtAnotherPicksNothingAndKeepsNoOtherDrawing() async {
        let sharp = Self.image(64)
        let state = Self.state(fetch: { _ in sharp })
        await state.loadPreview()
        state.zoom = .actual
        state.look(3)
        #expect(state.looking == 3 && state.picked == 2)
        #expect(state.zoom == .fit)
        #expect(state.preview == nil && state.image?.width == 16)
        state.look(9)
        #expect(state.looking == 3, "no ninth option")
    }

    @Test func itClosesOnceAndAnotherTakesItsPlace() {
        var closed: [Int] = []
        let center = QuestionFullScreenCenter()
        let first = Self.state(closed: { closed.append(1) }), second = Self.state(closed: { closed.append(2) })
        center.present(first)
        center.present(second)
        #expect(closed == [1])
        center.close(first)
        #expect(center.state === second, "a stale close leaves the newer one up")
        center.close(second)
        center.close(second)
        #expect(closed == [1, 2])
        #expect(center.state == nil)
    }
}
