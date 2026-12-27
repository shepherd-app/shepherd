import SwiftUI

/// The drawing full screen zooms when its caller gave none: the looked option's own picture, rasterized. It is
/// used only while that option still shows that picture, so a switch never leaves the last one's on screen.
struct SHQuestionPictureDrawing {
    struct Source: Equatable {
        var option: Int
        var image: Image
    }

    let source: Source
    let drawing: CGImage

    static func source(of option: Int, in pictures: [Int: SHQuestionPicture]) -> Source? {
        guard case .picture(let image, _)? = pictures[option] else { return nil }
        return Source(option: option, image: image)
    }

    @MainActor init?(_ source: Source) {
        let renderer = ImageRenderer(content: source.image)
        renderer.scale = SHPictureZoom.pixelsPerPoint
        guard let drawing = renderer.cgImage else { return nil }
        self.source = source
        self.drawing = drawing
    }

    /// What to zoom: the caller's drawing, else `own` while it is still of the picture looked at.
    static func shown(given: CGImage?, own: SHQuestionPictureDrawing?, source: Source?) -> CGImage? {
        if let given { return given }
        guard let own, own.source == source else { return nil }
        return own.drawing
    }
}
