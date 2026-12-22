import SwiftUI
import UIKit
import ImageIO
import ShepherdUI
import ShepherdProtocol
import ShepherdRemote

// Pictures in the thread (GXImagesSent, GXImagesReceived), adapted to the phone's width: a thumbnail for each image the host names, held
// in its place from the size the snapshot gives, so a picture lands without moving anything. Bytes come from the thread's
// `NativeThreadImages` (what the Mac fetches too: the host's pictures, and this device's own sends until pi has saved them); a
// thumbnail is decoded off the main thread at the size it is drawn, and kept, so a row scrolled back to draws at once.

extension EnvironmentValues {
    /// The thread's images; nil where the host does not serve them (a subagent's transcript, an older host).
    @Entry var threadImages: NativeThreadImages? = nil
    /// Opens the viewer on a message's images, at the one pressed.
    @Entry var viewImages: ThreadImageOpener = ThreadImageOpener { _, _ in }
}

/// A closure the environment compares by what it captured, so a thread redraw does not rebuild every thumbnail.
struct ThreadImageOpener: Equatable {
    private let store: ObjectIdentifier?
    private let hasImages: Bool
    let run: (ThreadImageSet, Int) -> Void

    init(store: AnyObject? = nil, hasImages: Bool = false, _ run: @escaping (ThreadImageSet, Int) -> Void) {
        self.store = store.map(ObjectIdentifier.init)
        self.hasImages = hasImages
        self.run = run
    }

    func callAsFunction(_ set: ThreadImageSet, _ index: Int) { run(set, index) }
    static func == (a: Self, b: Self) -> Bool { a.store == b.store && a.hasImages == b.hasImages }
}

/// The images of one message, in the order they are shown.
struct ThreadImageSet: Equatable {
    var refs: [NativeImageRef]
    var names: [String]
    var origin: String
}

/// Thumbnails already decoded, by image and size: a row that scrolls away and back, or a message whose picture is named by the host
/// after this device's own copy, draws without decoding again.
enum ThreadThumbnails {
    private static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 48 * 1024 * 1024
        return cache
    }()

    /// What a thumbnail is decoded to: the longest side of its box at 3x, whatever the screen (an iPad's 2x only has a little more).
    static func pixels(for box: CGSize) -> Int { Int((max(box.width, box.height) * 3).rounded(.up)) }

    private static func key(_ id: String, _ pixels: Int) -> NSString { "\(id)@\(pixels)" as NSString }

    static func cached(_ id: String, pixels: Int) -> UIImage? { cache.object(forKey: key(id, pixels)) }

    static func keep(_ image: UIImage, _ id: String, pixels: Int) {
        let cost = Int(image.size.width * image.scale * image.size.height * image.scale) * 4
        cache.setObject(image, forKey: key(id, pixels), cost: cost)
    }

    /// `data` no larger than `longestSide` pixels, its bitmap made here (so off the main thread, never while drawing). ImageIO scales
    /// while it decodes: a 4096-pixel screenshot is never a full bitmap just to be drawn 240 points wide.
    nonisolated static func decode(_ data: Data, longestSide: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: max(1, longestSide)]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map { UIImage(cgImage: $0) }
    }
}

/// What one image has become: nothing yet, a picture, or a reason it is not one.
@MainActor @Observable
final class ThreadImageLoad {
    enum State: Equatable {
        case loading
        case picture(UIImage)
        case unavailable
        case failed(String)
    }

    /// What a fetch the thread stopped says, with a Retry beside it.
    static let interrupted = "The connection was interrupted."

    private(set) var state: State

    /// A picture already decoded is there from the first frame.
    init(_ ref: NativeImageRef, pixels: Int) {
        state = ThreadThumbnails.cached(ref.id, pixels: pixels).map(State.picture) ?? .loading
    }

    /// Shows `ref`. A picture already on screen stays until the next one is ready (the host naming a send's pictures after this device's own
    /// copy: same picture, so nothing blinks), and a cancelled task (the row left the screen) changes nothing.
    func show(_ ref: NativeImageRef, pixels: Int, images: NativeThreadImages?) async {
        if let hit = ThreadThumbnails.cached(ref.id, pixels: pixels) { state = .picture(hit); return }
        guard let images else { state = .unavailable; return }
        if case .picture = state {} else { state = .loading }
        let outcome = await images.image(ref)
        guard !Task.isCancelled else { return }
        switch outcome {
        case .image(let data):
            let decoded = await Task.detached(priority: .userInitiated) { ThreadThumbnails.decode(data, longestSide: pixels) }.value
            guard !Task.isCancelled else { return }
            if let decoded {
                ThreadThumbnails.keep(decoded, ref.id, pixels: pixels)
                state = .picture(decoded)
            } else {
                state = .unavailable
            }
        case .unavailable: state = .unavailable
        case .failed(let why): state = .failed(why)
        // The thread stopped the fetch, not this row (which returned above): the image may still be there.
        case .cancelled: state = .failed(Self.interrupted)
        }
    }

    func failedAgain() { if case .failed = state { state = .loading } }
}

/// One image in the thread: its thumbnail, or the chip that stands for one the thread does not draw. Pressing it opens the viewer.
struct ThreadImageThumb: View {
    let ref: NativeImageRef
    let name: String
    let size: CGSize
    let radius: CGFloat
    let open: () -> Void
    @Environment(\.threadImages) private var images
    @State private var load: ThreadImageLoad
    @State private var attempt = 0

    init(ref: NativeImageRef, name: String, size: CGSize, radius: CGFloat, open: @escaping () -> Void) {
        self.ref = ref
        self.name = name
        self.size = size
        self.radius = radius
        self.open = open
        _load = State(initialValue: ThreadImageLoad(ref, pixels: ThreadThumbnails.pixels(for: size)))
    }

    private struct Key: Equatable {
        var id: String
        var attempt: Int
    }

    var body: some View {
        Group {
            switch load.state {
            case .unavailable:
                SHThreadImageChip(name: name, detail: "not available")
            case .picture(let image):
                SHThreadImage(name: name, size: size, content: .picture(Image(uiImage: image)), radius: radius, fitsWidth: true, open: open)
            case .failed:
                SHThreadImage(name: name, size: size, content: .failed, radius: radius, fitsWidth: true, open: {},
                              retry: { load.failedAgain(); attempt += 1 })
            case .loading:
                SHThreadImage(name: name, size: size, content: .loading, radius: radius, fitsWidth: true, open: open)
            }
        }
        // Starts when the row comes on screen and stops when it leaves; a Retry starts it again.
        .task(id: Key(id: ref.id, attempt: attempt)) {
            await load.show(ref, pixels: ThreadThumbnails.pixels(for: size), images: images)
        }
    }
}

/// The pictures of a sent message, above its words in the bubble (GXImagesSent): one per row, down a column at the bubble's trailing side.
struct SentImages: View {
    let refs: [NativeImageRef]
    let names: [String]
    let origin: String
    @Environment(\.shUserBubbleMetrics) private var metrics
    @Environment(\.viewImages) private var view

    var body: some View {
        // The bubble's measure less its padding is the most a picture takes; its height follows the width, a little under the received ones'.
        let widest = metrics.maxWidth - 2 * metrics.horizontal
        let tallest = min(SHThreadImageMetrics.receivedTallest, (widest * 0.66).rounded())
        VStack(alignment: .trailing, spacing: SH.Space.m) {
            ForEach(Array(refs.enumerated()), id: \.offset) { index, ref in
                ThreadImageThumb(ref: ref, name: names.indices.contains(index) ? names[index] : "Image \(index + 1)",
                                 size: SHThreadImageMetrics.box(width: ref.width, height: ref.height, widest: widest, tallest: tallest),
                                 radius: SHThreadImageMetrics.sentRadius) {
                    view(ThreadImageSet(refs: refs, names: names, origin: origin), index)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(refs.count) image\(refs.count == 1 ? "" : "s") you sent")
    }
}

/// Images the agent made or a tool returned, where they happened (GXImagesReceived): one per row, down a column.
struct ReceivedImages: View {
    let refs: [NativeImageRef]
    @Environment(\.viewImages) private var view

    var body: some View {
        VStack(alignment: .leading, spacing: SHThreadImageMetrics.receivedGap) {
            ForEach(Array(refs.enumerated()), id: \.offset) { index, ref in
                ThreadImageThumb(ref: ref, name: "Image \(index + 1)",
                                 size: SHThreadImageMetrics.box(width: ref.width, height: ref.height,
                                                                widest: SHThreadImageMetrics.receivedWidest,
                                                                tallest: SHThreadImageMetrics.receivedTallest),
                                 radius: SHThreadImageMetrics.receivedRadius) {
                    view(ThreadImageSet(refs: refs, names: refs.indices.map { "Image \($0 + 1)" }, origin: "From the agent"), index)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(refs.count) image\(refs.count == 1 ? "" : "s") from the agent")
    }
}

extension SHProsePictures {
    /// The pictures of a turn whose host serves the files its prose shows; nil when it names none.
    @MainActor init?(_ images: [NativeReplyImage]) {
        guard !images.isEmpty else { return nil }
        self.init(key: images) { image in
            images.firstIndex { $0.source == image.source }.map { AnyView(ReplyPicture(images: images, index: $0, alt: image.alt).id(images[$0].imageID)) }
        }
    }
}

/// An image in the agent's prose, from a file on its host: at the size the Mac that has the file draws it (`SHProseImageView`),
/// its place held from the size the snapshot names. Pressing it opens the viewer on the turn's pictures.
private struct ReplyPicture: View {
    let images: [NativeReplyImage]
    let index: Int
    let alt: String
    @Environment(\.viewImages) private var view

    private static func fileName(_ source: String) -> String {
        let name = (source as NSString).lastPathComponent
        return name.removingPercentEncoding ?? name
    }

    var body: some View {
        let image = images[index]
        ThreadImageThumb(ref: image.ref, name: alt.isEmpty ? Self.fileName(image.source) : alt,
                         size: SHThreadImageMetrics.box(width: image.width, height: image.height,
                                                        widest: SHThreadMetrics.proseImageMaxWidth, tallest: SHThreadMetrics.proseImageMaxHeight),
                         radius: SH.Radius.m) {
            view(ThreadImageSet(refs: images.map(\.ref), names: images.map { Self.fileName($0.source) }, origin: "From the agent"), index)
        }
    }
}
