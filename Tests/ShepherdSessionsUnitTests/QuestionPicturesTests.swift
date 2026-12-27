import CoreGraphics
import Foundation
import ImageIO
import Testing
import ShepherdProtocol
@testable import ShepherdSessions

/// AskPics: a question's picture is cut where the agent asked, in the board's CSS px, and fitted within the thread's image limits.
@Suite("Question pictures")
struct QuestionPicturesTests {
    static func png(width: Int, height: Int) -> Data {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0.9, green: 0.2, blue: 0.1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
        context.setFillColor(CGColor(red: 0.1, green: 0.2, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: width / 2, y: 0, width: width - width / 2, height: height))
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return data as Data
    }

    static func size(_ data: Data) -> (Int, Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        return (image.width, image.height)
    }

    @Test func aCropInCSSPixelsLandsOnTheBoardsDrawnPixels() throws {
        // A 100 × 50 board drawn at 2x: its right half, the top 25 CSS px.
        let drawn = try #require(QuestionPictures.prepare(Self.png(width: 200, height: 100), crop: [50, 0, 50, 25], cssWidth: 100))
        #expect(drawn.width == 100 && drawn.height == 50)
        #expect(Self.size(drawn.png).map { [$0.0, $0.1] } == [100, 50])
        #expect(drawn.sha256.count == 64)
    }

    @Test func fullscreenFitsTheSameCropAtHigherResolution() throws {
        let data = Self.png(width: 4000, height: 300)
        for (width, crop): (Double?, [Double]) in [(2000, [500, 0, 1200, 100]), (nil, [1000, 0, 2400, 200])] {
            let thumbnail = try #require(QuestionPictures.prepare(data, crop: crop, cssWidth: width))
            let larger = try #require(QuestionPictures.prepare(data, crop: crop, cssWidth: width, preview: true))
            #expect(thumbnail.width == 1600)
            #expect(larger.width == 2400 && larger.height == 200)
            #expect(larger.png.count <= NativeQuestionPreview.maxBytes)
        }
    }

    @Test func invalidCropsNeverExposeSourcePixels() {
        let data = Self.png(width: 200, height: 100)
        let invalid: [[Double]] = [[150, 50, 500, 500], [0, 0, 0, 10], [400, 400, 10, 10],
                                   [-1, 0, 5, 5], [1, 1, 1], [0, 0, .infinity, 1], [0, 0, 1, 0.01]]
        for preview in [false, true] {
            for crop in invalid {
                #expect(QuestionPictures.prepare(data, crop: crop, cssWidth: nil, preview: preview) == nil)
            }
            #expect(QuestionPictures.prepare(data, crop: [0, 41, 50, 10], cssWidth: 100, preview: preview) == nil)
            #expect(QuestionPictures.prepare(data, crop: [1, 1, 2, 2], cssWidth: 0, preview: preview) == nil)
        }
    }

    @Test func aLargePictureIsFittedAndWhatIsNotAnImageIsRefused() throws {
        let fitted = try #require(QuestionPictures.prepare(Self.png(width: 3200, height: 800), crop: nil, cssWidth: nil))
        #expect(fitted.width == QuestionPictures.longestSide && fitted.height == 400)
        #expect(fitted.png.count <= NativeImage.maxBytes)
        #expect(QuestionPictures.prepare(Data("not a picture".utf8), crop: nil, cssWidth: nil) == nil)
    }

    /// A source is measured by its header before anything is decoded: past the cap it is refused.
    @Test func aSourceWithTooManyPixelsIsRefusedBeforeItIsDecoded() {
        #expect(QuestionPictures.prepare(Self.png(width: 200, height: 100), crop: nil, cssWidth: nil, maxPixels: 19_999) == nil)
        #expect(QuestionPictures.prepare(Self.png(width: 200, height: 100), crop: nil, cssWidth: nil, maxPixels: 20_000) != nil)
        #expect(QuestionPictures.maxSourcePixels == 64_000_000)
    }

    /// A source larger than the decode bound is decoded down to it, and a crop still lands where it was asked.
    @Test func aLargeSourceIsDecodedDownAndItsCropStillLands() throws {
        let side = QuestionPictures.decodeLongestSide * 2
        // The right half of an 8192 × 64 source: decoded at 4096 wide, cut to 2048, fitted to 1600.
        let drawn = try #require(QuestionPictures.prepare(Self.png(width: side, height: 64), crop: [Double(side / 2), 0, Double(side / 2), 64], cssWidth: nil))
        #expect(drawn.width == QuestionPictures.longestSide && drawn.height == 25)
    }

    /// Image paths: only inside the allowed places, after symlinks and `..` are resolved.
    @Test func anImagePathIsAllowedOnlyInsideItsPlacesAfterResolvingLinks() throws {
        let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("qp-\(UUID().uuidString)")
        let thread = base.appendingPathComponent("acme-web")
        let elsewhere = base.appendingPathComponent("Pictures")
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: thread, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let inside = thread.appendingPathComponent("shot.png")
        let outside = elsewhere.appendingPathComponent("private.png")
        try Data().write(to: inside)
        try Data().write(to: outside)
        try FileManager.default.createSymbolicLink(at: thread.appendingPathComponent("link.png"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: thread.appendingPathComponent("photos"), withDestinationURL: elsewhere)
        let roots = [thread.path]
        #expect(QuestionPictures.allowedPath(inside.path, roots: roots) == QuestionPictures.realPath(inside.path))
        #expect(QuestionPictures.allowedPath(thread.path + "/link.png", roots: roots) == nil, "a link out of the folder")
        #expect(QuestionPictures.allowedPath(thread.path + "/photos/private.png", roots: roots) == nil, "a linked folder")
        #expect(QuestionPictures.allowedPath(thread.path + "/../Pictures/private.png", roots: roots) == nil, "..")
        #expect(QuestionPictures.allowedPath(thread.path + "/missing.png", roots: roots) == nil)
        #expect(QuestionPictures.allowedPath("shot.png", roots: roots) == nil, "relative")
        #expect(QuestionPictures.allowedPath(thread.path, roots: roots) == nil, "the folder itself is no picture")
        // /tmp is /private/tmp: either spelling of a file in it is allowed under either root.
        let temporary = "/tmp/qp-\(UUID().uuidString).png"
        try Data().write(to: URL(fileURLWithPath: temporary))
        defer { try? FileManager.default.removeItem(atPath: temporary) }
        #expect(QuestionPictures.allowedPath(temporary, roots: ["/tmp"]) == "/private" + temporary)
        #expect(QuestionPictures.allowedPath("/private" + temporary, roots: ["/tmp"]) != nil)
        #expect(QuestionPictures.allowedPath(outside.path, roots: roots) == nil)
    }
}
