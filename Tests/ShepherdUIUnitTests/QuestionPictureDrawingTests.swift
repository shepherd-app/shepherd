import CoreGraphics
import SwiftUI
import Testing
@testable import ShepherdUI

/// The touch viewer's picture for a caller that gives no drawing of its own.
@Suite("Question picture drawing")
@MainActor
struct QuestionPictureDrawingTests {
    static func image(width: Int, height: Int) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    /// As the dock publishes it: a new value each render, at two pixels to a point.
    static func picture(_ image: CGImage) -> SHQuestionPicture {
        .picture(Image(decorative: image, scale: 2), size: CGSize(width: image.width, height: image.height))
    }

    let first = QuestionPictureDrawingTests.image(width: 40, height: 20)
    let second = QuestionPictureDrawingTests.image(width: 16, height: 32)
    var pictures: [Int: SHQuestionPicture] { [1: Self.picture(first), 2: Self.picture(second), 3: .loading] }

    func made(_ option: Int) throws -> SHQuestionPictureDrawing {
        try #require(SHQuestionPictureDrawing.source(of: option, in: pictures).flatMap(SHQuestionPictureDrawing.init))
    }

    func shown(_ option: Int, own: SHQuestionPictureDrawing?, given: CGImage? = nil,
               pictures: [Int: SHQuestionPicture]? = nil) -> CGImage? {
        SHQuestionPictureDrawing.shown(given: given, own: own,
                                       source: SHQuestionPictureDrawing.source(of: option, in: pictures ?? self.pictures))
    }

    @Test func withNoDrawingGivenTheOptionsOwnPictureIsShownAtItsPixels() throws {
        let own = try made(1)
        let drawing = try #require(shown(1, own: own), "the same picture, built again for this render, still matches")
        #expect(drawing.width == 40 && drawing.height == 20)
    }

    @Test func aGivenDrawingIsShownInstead() throws {
        let own = try made(1)
        #expect(shown(1, own: own, given: second) === second)
    }

    @Test func anotherSelectionNeverShowsTheLastOnesDrawing() throws {
        let own = try made(1)
        #expect(shown(2, own: own) == nil, "not until its own is made")
        let next = try #require(shown(2, own: try made(2)))
        #expect(next.width == 16 && next.height == 32)
        #expect(shown(3, own: own) == nil, "still being drawn")
        #expect(shown(1, own: own, pictures: [1: Self.picture(second)]) == nil, "the option's picture was drawn again")
    }
}
