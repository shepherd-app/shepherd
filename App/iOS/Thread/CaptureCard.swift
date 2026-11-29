import SwiftUI
import UIKit
import ImageIO
import ShepherdUI
import ShepherdProtocol
import ShepherdRemote

// A screen capture sent from the Mac (MobileCapture): its contact sheet in the bubble, then
// "▶ Capture 0:14 · 1 frame", and the note under it. The phone shows captures; it doesn't record.

extension MobileLayout {
    /// The capture card's triangle before "Capture".
    static let captureGlyph: CGFloat = 10
    /// The contact sheet is decoded no larger than this many pixels on its long side.
    static let captureThumbnailPixels: CGFloat = 1200
}

extension EnvironmentValues {
    /// The thread's images, for a capture card's contact sheet; nil where the host serves none.
    @Entry var threadImages: NativeThreadImages? = nil
}

/// The head of a capture's bubble: the contact sheet, then its label.
struct CaptureCardHead: View {
    let capture: NativeCaptureCard
    let sheet: NativeImageRef?

    var body: some View {
        let sh = Color.sh
        VStack(alignment: .leading, spacing: SH.Space.m) {
            if let sheet { CaptureSheetImage(ref: sheet) }
            HStack(alignment: .firstTextBaseline, spacing: SH.Space.s) {
                SHGlyph.capture.image
                    .font(.shSans(MobileLayout.captureGlyph))
                    .foregroundStyle(sh.textSecondary)
                    .accessibilityHidden(true)
                Text("Capture").font(.sh(.headline)).foregroundStyle(sh.textPrimary)
                Text(capture.duration + " · " + capture.shortMeta).font(.sh(.ui)).foregroundStyle(sh.textSecondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Screen capture, \(capture.shortMeta)")
    }
}

/// The contact sheet, fetched from the thread's host as it comes on screen; a quiet box until then
/// and where the host doesn't serve it.
struct CaptureSheetImage: View {
    let ref: NativeImageRef
    @Environment(\.threadImages) private var images
    @State private var picture: UIImage?

    private var aspect: CGFloat {
        guard let width = ref.width, let height = ref.height, width > 0, height > 0 else { return 16.0 / 10.0 }
        return CGFloat(width) / CGFloat(height)
    }

    var body: some View {
        let sh = Color.sh
        Group {
            if let picture {
                Image(uiImage: picture).resizable().aspectRatio(contentMode: .fit)
            } else {
                Rectangle().fill(sh.bgSunken).aspectRatio(aspect, contentMode: .fit)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: SH.Radius.l))
        .shBorder(sh.lineSubtle, radius: SH.Radius.l)
        .accessibilityLabel("Contact sheet")
        .task(id: ref.id) {
            guard picture == nil, let images, case .image(let data) = await images.image(ref) else { return }
            let pixels = MobileLayout.captureThumbnailPixels
            let decoded = await Task.detached(priority: .userInitiated) { Self.decode(data, longestSide: pixels) }.value
            if !Task.isCancelled { picture = decoded }
        }
    }

    nonisolated static func decode(_ data: Data, longestSide: CGFloat) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: Int(longestSide)]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map { UIImage(cgImage: $0) }
    }
}
