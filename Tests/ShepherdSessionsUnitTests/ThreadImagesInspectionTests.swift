import AppKit
import Foundation
import Testing
@testable import ShepherdSessions

@Suite("Thread images inspection")
struct ThreadImagesInspectionTests {
    private static func validImage(_ type: NSBitmapImageRep.FileType, side: Int = 8) throws -> Data {
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        return try #require(rep.representation(using: type, properties: [:]))
    }

    private static func rawIHDR(width: UInt32 = 8, height: UInt32 = 8, bitDepth: UInt8 = 8, colorType: UInt8 = 6,
                                badCRC: Bool = false, trailingGarbage: Data = Data()) -> Data {
        var data = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x0D]) // IHDR length = 13
        data.append(contentsOf: [0x49, 0x48, 0x44, 0x52]) // IHDR
        var w = width.bigEndian, h = height.bigEndian
        withUnsafeBytes(of: &w) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &h) { data.append(contentsOf: $0) }
        data.append(contentsOf: [bitDepth, colorType, 0, 0, 0])
        // 4-byte CRC (deliberately invalid when badCRC or truncated header-only)
        data.append(contentsOf: badCRC ? [0xDE, 0xAD, 0xBE, 0xEF] : [0x00, 0x00, 0x00, 0x00])
        data.append(trailingGarbage)
        return data
    }

    @Test func rejectsTruncated33BytePNGHeaderAndInvalidCRCGarbage() {
        let headerOnly = Self.rawIHDR(width: 8, height: 8, bitDepth: 8, colorType: 6)
        #expect(headerOnly.count == 33)
        #expect(ThreadImages.inspect(headerOnly) == nil, "33-byte header-only PNG without IDAT/IEND must be rejected")

        let badCRCWithGarbage = Self.rawIHDR(width: 8, height: 8, bitDepth: 8, colorType: 6, badCRC: true,
                                             trailingGarbage: Data("not-a-png-chunk-garbage".utf8))
        #expect(ThreadImages.inspect(badCRCWithGarbage) == nil, "invalid CRC + trailing garbage must be rejected")
    }

    @Test(arguments: [
        (UInt8(16), UInt8(3)), // indexed color cannot have 16-bit depth
        (UInt8(4), UInt8(2)),  // truecolor cannot have 4-bit depth
        (UInt8(2), UInt8(6)),  // truecolor+alpha cannot have 2-bit depth
        (UInt8(1), UInt8(4)),  // grayscale+alpha cannot have 1-bit depth
    ])
    func rejectsIllegalPNGColorAndBitDepthCombinations(bitDepth: UInt8, colorType: UInt8) {
        let illegal = Self.rawIHDR(width: 8, height: 8, bitDepth: bitDepth, colorType: colorType)
        #expect(ThreadImages.inspect(illegal) == nil)
    }

    @Test func acceptsValidPNGJPEGAndGIFControls() throws {
        let png = try Self.validImage(.png, side: 12)
        let pngMeta = try #require(ThreadImages.inspect(png))
        #expect(pngMeta.mimeType == "image/png" && pngMeta.width == 12 && pngMeta.height == 12 && pngMeta.byteCount == png.count && pngMeta.hash.count == 64)

        let jpeg = try Self.validImage(.jpeg, side: 10)
        let jpegMeta = try #require(ThreadImages.inspect(jpeg))
        #expect(jpegMeta.mimeType == "image/jpeg" && jpegMeta.width == 10 && jpegMeta.height == 10)

        let gif = try Self.validImage(.gif, side: 6)
        let gifMeta = try #require(ThreadImages.inspect(gif))
        #expect(gifMeta.mimeType == "image/gif" && gifMeta.width == 6 && gifMeta.height == 6)
    }
}
