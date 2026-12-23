import CoreGraphics

/// The pixel at (x, y) of an image, from its top-left, as 0...255 red, green and blue.
public func pixel(_ image: CGImage, _ x: Int, _ y: Int) -> (Int, Int, Int) {
    drawnPixel(image, at: CGPoint(x: -x, y: -(image.height - 1 - y)))
}

/// The pixel at the middle of `image`, as 0...255 red, green and blue.
public func middle(_ image: CGImage) -> (Int, Int, Int) {
    drawnPixel(image, at: CGPoint(x: -image.width / 2, y: -image.height / 2))
}

/// Each channel of `color` is within `tolerance` of `expected`'s.
public func near(_ color: (Int, Int, Int), _ expected: (Int, Int, Int), tolerance: Int = 12) -> Bool {
    abs(color.0 - expected.0) <= tolerance && abs(color.1 - expected.1) <= tolerance && abs(color.2 - expected.2) <= tolerance
}

private func drawnPixel(_ image: CGImage, at origin: CGPoint) -> (Int, Int, Int) {
    var bytes = [UInt8](repeating: 0, count: 4)
    let context = CGContext(data: &bytes, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.draw(image, in: CGRect(origin: origin, size: CGSize(width: image.width, height: image.height)))
    return (Int(bytes[0]), Int(bytes[1]), Int(bytes[2]))
}
