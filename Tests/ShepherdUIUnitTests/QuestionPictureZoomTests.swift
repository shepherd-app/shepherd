import CoreGraphics
import Testing
@testable import ShepherdUI

/// How large a question's picture is drawn on a full screen: Fit, Fill, 100%, and − and +.
@Suite("Question picture zoom")
struct QuestionPictureZoomTests {
    /// A 1440 × 900 board, as the host draws it at 2x.
    static let board = SHPictureZoom.natural(width: 2880, height: 1800)
    static let phone = CGSize(width: 390, height: 604)
    static let window = CGSize(width: 1134, height: 597)

    @Test func oneHundredPercentIsHalfThePicturesPixels() {
        #expect(Self.board == CGSize(width: 1440, height: 900))
        #expect(SHPictureZoom.actual.scale(natural: Self.board, room: Self.window) == 1)
    }

    @Test func fitShowsTheWholePictureAndFillCoversTheRoom() {
        #expect(SHPictureZoom.fit.scale(natural: Self.board, room: Self.phone) == 390.0 / 1440)
        #expect(SHPictureZoom.fill.scale(natural: Self.board, room: Self.phone) == 604.0 / 900)
        #expect(SHPictureZoom.fit.scale(natural: Self.board, room: Self.window) == 597.0 / 900)
    }

    /// A crop smaller than the window is enlarged by Fit, as AskFullMac-crop draws it.
    @Test func fitEnlargesASmallCrop() {
        let crop = SHPictureZoom.natural(width: 1574, height: 772)
        #expect(SHPictureZoom.fit.scale(natural: crop, room: Self.window) == 1134.0 / 787)
    }

    @Test(arguments: [
        (true, CGSize(width: 1440, height: 900), SHPictureZoom.fill),
        (true, CGSize(width: 390, height: 844), SHPictureZoom.fit),
        (true, CGSize(width: 500, height: 500), SHPictureZoom.fit),
        (false, CGSize(width: 1440, height: 900), SHPictureZoom.fit),
    ])
    func onlyAWidePictureOnANarrowScreenOpensFilled(narrow: Bool, natural: CGSize, opening: SHPictureZoom) {
        #expect(SHPictureZoom.opening(narrow: narrow, natural: natural) == opening)
    }

    @Test func plusAndMinusStepFromWhatIsOnScreen() {
        let fit = 597.0 / 900
        let closer = SHPictureZoom.fit.stepped(closer: true, natural: Self.board, room: Self.window)
        #expect(closer == .scaled(fit * 1.25))
        #expect(closer.stepped(closer: false, natural: Self.board, room: Self.window) == .scaled(fit * 1.25 / 1.25))
    }

    /// − stops with the whole picture on screen (or at 100% for one smaller than that); + stops at 4× its size.
    @Test func zoomStopsAtTheWholePictureAndAtFourTimesItsSize() {
        #expect(SHPictureZoom.fit.stepped(closer: false, natural: Self.board, room: Self.window) == .scaled(597.0 / 900))
        #expect(SHPictureZoom.scaled(3.9).stepped(closer: true, natural: Self.board, room: Self.window) == .scaled(4))
        let small = CGSize(width: 100, height: 100)
        #expect(SHPictureZoom.limits(natural: small, room: Self.window).lowerBound == 1)
        // Filling the room with a tiny picture needs more than 4×, and may have it.
        #expect(SHPictureZoom.limits(natural: small, room: Self.window).upperBound == 11.34)
    }

    /// The sharper drawing arrives: a pinched picture stays the size it was on screen; Fit, Fill and 100% keep
    /// their meaning.
    @Test func aSharperPictureKeepsAPinchedSize() {
        #expect(SHPictureZoom.scaled(2).replacing(width: 800, with: 1600) == .scaled(1))
        #expect(SHPictureZoom.scaled(2).replacing(width: 0, with: 1600) == .scaled(2))
        for named in [SHPictureZoom.fit, .fill, .actual] { #expect(named.replacing(width: 800, with: 1600) == named) }
    }

    @Test func anUnmeasuredRoomDrawsAtTheOwnSize() {
        #expect(SHPictureZoom.fit.scale(natural: Self.board, room: .zero) == 1)
        #expect(SHPictureZoom.fill.scale(natural: .zero, room: Self.window) == 1)
    }
}
