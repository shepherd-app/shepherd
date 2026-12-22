import AppKit
import SwiftUI

/// Draws a window region into comparable pixels.
@MainActor
enum FrameTimer {
    /// One drawing of a region: RGBA bytes, one pixel per point, rows from the top.
    struct Capture: Equatable {
        let data: Data
        let bytesPerRow: Int
        let width: Int
        let height: Int

        /// The pixels that differ from the background (the first pixel): zero means nothing is drawn.
        var ink: Int {
            data.withUnsafeBytes { raw -> Int in
                let p = raw.bindMemory(to: UInt8.self)
                guard p.count >= 4 else { return 0 }
                let (r, g, b) = (Int(p[0]), Int(p[1]), Int(p[2]))
                var count = 0
                for y in 0..<height {
                    let row = y * bytesPerRow
                    for x in 0..<width {
                        let i = row + x * 4
                        if abs(Int(p[i]) - r) > 12 || abs(Int(p[i + 1]) - g) > 12 || abs(Int(p[i + 2]) - b) > 12 { count += 1 }
                    }
                }
                return count
            }
        }

        /// The row, in points from the top, of the lowest pixel that differs from the background (the first pixel); -1 when nothing is
        /// drawn. Where the end of a thread sits in a window, whatever its height.
        var inkBottom: Int {
            data.withUnsafeBytes { raw -> Int in
                let p = raw.bindMemory(to: UInt8.self)
                guard p.count >= 4 else { return -1 }
                let (r, g, b) = (Int(p[0]), Int(p[1]), Int(p[2]))
                for y in stride(from: height - 1, through: 0, by: -1) {
                    let row = y * bytesPerRow
                    for x in 0..<width {
                        let i = row + x * 4
                        if abs(Int(p[i]) - r) > 12 || abs(Int(p[i + 1]) - g) > 12 || abs(Int(p[i + 2]) - b) > 12 { return y }
                    }
                }
                return -1
            }
        }

        /// The longest run of rows, in points, that draw only the background (the first pixel):
        /// a blank region inside a long row, which a count of ink cannot see.
        var longestBlankBand: Int {
            data.withUnsafeBytes { raw -> Int in
                let p = raw.bindMemory(to: UInt8.self)
                guard p.count >= 4 else { return 0 }
                let (r, g, b) = (Int(p[0]), Int(p[1]), Int(p[2]))
                var longest = 0, run = 0
                for y in 0..<height {
                    let row = y * bytesPerRow
                    var blank = true
                    for x in 0..<width {
                        let i = row + x * 4
                        if abs(Int(p[i]) - r) > 12 || abs(Int(p[i + 1]) - g) > 12 || abs(Int(p[i + 2]) - b) > 12 { blank = false; break }
                    }
                    run = blank ? run + 1 : 0
                    longest = max(longest, run)
                }
                return longest
            }
        }
    }

    /// Draws `region` once.
    static func capture(_ window: OffscreenWindow, _ region: CGRect) -> Capture {
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(region.width.rounded(.up)), pixelsHigh: Int(region.height.rounded(.up)),
                                      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                      bytesPerRow: 0, bitsPerPixel: 0)!
        bitmap.size = region.size
        window.host.cacheDisplay(in: region, to: bitmap)
        return Capture(data: Data(bytes: bitmap.bitmapData!, count: bitmap.bytesPerPlane), bytesPerRow: bitmap.bytesPerRow,
                       width: bitmap.pixelsWide, height: bitmap.pixelsHigh)
    }
}
