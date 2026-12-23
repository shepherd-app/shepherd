import CoreGraphics
import Foundation
import ImageIO
import ShepherdCore
import UniformTypeIdentifiers

/// The picture a person chose, as the PNG a space keeps: whole, centered on a clear square of at most `pixels` a side.
public enum SpaceIconImage {
    public static let pixels = 256

    public static func png(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        // An .icns or .ico holds the picture at several sizes.
        let widths = (0..<min(CGImageSourceGetCount(source), 32)).map { index in
            (CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any])?[kCGImagePropertyPixelWidth] as? Int ?? 0
        }
        guard let largest = widths.indices.max(by: { widths[$0] < widths[$1] }), widths[largest] > 0,
              let image = CGImageSourceCreateThumbnailAtIndex(source, largest, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: pixels,
              ] as CFDictionary) else { return nil }
        let side = max(image.width, image.height)
        guard let color = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: color, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: (side - image.width) / 2, y: (side - image.height) / 2, width: image.width, height: image.height))
        let output = NSMutableData()
        guard let square = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, square, nil)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }
}

/// A space's icon as a settings page shows it.
public struct SpaceIconFacts: Equatable, Sendable {
    public var space: SpaceID
    public var name: String
    /// The 48px PNG the sidebar draws; nil when the space has none and its initials stand in.
    public var png: Data?
    /// A person chose it (`.shepherd/icon.png`), so it can go back to the project's own.
    public var chosen: Bool

    /// The icon of the first shown space of `state` that `matches`; nil when there is none.
    public init?(in state: ShepherdState, where matches: (Space) -> Bool) {
        guard let space = state.spaces.first(where: { !$0.hidden && matches($0) }) else { return nil }
        self.space = space.id
        name = space.name
        png = state.sidebarIcons?[space.id.rawValue]
        chosen = state.chosenSpaceIcons?.contains(space.id.rawValue) == true
    }

    /// Where the icon came from.
    public var source: String {
        chosen ? ".shepherd/icon.png" : png != nil ? "Found in the project" : "None found in the project"
    }
}
