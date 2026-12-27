import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// A question's picture on a full screen (AskFull* boards): how large it is drawn, and the native view that
// draws it that large, panned by a scroll or a drag and zoomed by a pinch.

/// How a full screen picture is sized: whole (Fit), covering the room (Fill, narrow touch screens), at its own
/// size (100%), or where a pinch or − and + left it.
public enum SHPictureZoom: Hashable, Sendable {
    case fit
    case fill
    case actual
    case scaled(CGFloat)

    /// Pictures are drawn at 2x (a board's CSS px, a screenshot's points), so 100% is half their pixels.
    public static let pixelsPerPoint: CGFloat = 2
    /// One press of − or +.
    public static let step: CGFloat = 1.25
    /// The furthest in, times 100%; further where filling the room needs it.
    public static let maximumScale: CGFloat = 4

    /// A picture's size at 100%, from its pixels.
    public static func natural(width: Int, height: Int) -> CGSize {
        CGSize(width: CGFloat(width) / pixelsPerPoint, height: CGFloat(height) / pixelsPerPoint)
    }

    /// How a picture opens: on a narrow screen a wide one fills it (Fit would leave it a thin strip), else whole.
    public static func opening(narrow: Bool, natural: CGSize) -> SHPictureZoom {
        narrow && natural.width > natural.height ? .fill : .fit
    }

    /// The smallest and largest a picture is drawn in `room`: whole (or 100%, for one smaller than that) up to
    /// `maximumScale`.
    public static func limits(natural: CGSize, room: CGSize) -> ClosedRange<CGFloat> {
        let fit = SHPictureZoom.fit.ratio(natural: natural, room: room, with: min)
        let fill = SHPictureZoom.fit.ratio(natural: natural, room: room, with: max)
        return min(fit, 1)...max(maximumScale, fill)
    }

    /// Points drawn per point of `natural` in `room`.
    public func scale(natural: CGSize, room: CGSize) -> CGFloat {
        switch self {
        case .fit: ratio(natural: natural, room: room, with: min)
        case .fill: ratio(natural: natural, room: room, with: max)
        case .actual: 1
        case .scaled(let scale): Self.clamp(scale, to: Self.limits(natural: natural, room: room))
        }
    }

    /// One press of + (`closer`) or −, from what is on screen.
    public func stepped(closer: Bool, natural: CGSize, room: CGSize) -> SHPictureZoom {
        let next = scale(natural: natural, room: room) * (closer ? Self.step : 1 / Self.step)
        return .scaled(Self.clamp(next, to: Self.limits(natural: natural, room: room)))
    }

    /// The zoom after a sharper picture of the same thing replaces one `old` wide at 100% with one `new` wide: a
    /// pinched scale keeps the picture the same size on screen; the named ones mean what they say.
    public func replacing(width old: CGFloat, with new: CGFloat) -> SHPictureZoom {
        guard case .scaled(let scale) = self, old > 0, new > 0 else { return self }
        return .scaled(scale * old / new)
    }

    private func ratio(natural: CGSize, room: CGSize, with pick: (CGFloat, CGFloat) -> CGFloat) -> CGFloat {
        guard natural.width > 0, natural.height > 0, room.width > 0, room.height > 0 else { return 1 }
        return pick(room.width / natural.width, room.height / natural.height)
    }

    private static func clamp(_ value: CGFloat, to range: ClosedRange<CGFloat>) -> CGFloat {
        min(max(value, range.lowerBound), range.upperBound)
    }
}

public enum SHPictureStageMetrics {
    /// Mac (AskFullStage): 8pt of the stage round a fitted picture, its corners 10pt.
    public static let macInset: CGFloat = SH.Space.m
    public static let radius: CGFloat = 10
}

/// The picture at `zoom`, centred while it is smaller than the stage and panned once it is larger. A pinch
/// writes `zoom`; `tap` hears a tap on touch. Give it an identity per picture: a sharper drawing of the same one
/// keeps the place.
public struct SHZoomablePicture: View {
    let image: CGImage
    @Binding var zoom: SHPictureZoom
    let inset: CGFloat
    let label: String
    let tap: (() -> Void)?

    public init(image: CGImage, zoom: Binding<SHPictureZoom>, inset: CGFloat = 0, label: String, tap: (() -> Void)? = nil) {
        self.image = image
        _zoom = zoom
        self.inset = inset
        self.label = label
        self.tap = tap
    }

    public var body: some View {
        SHZoomScroll(image: image, zoom: $zoom, inset: inset, tap: tap)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            .accessibilityAddTraits(.isImage)
            // A tap hides and shows the controls; VoiceOver's press does the same.
            .accessibilityAction { tap?() }
    }
}

#if os(macOS)
private struct SHZoomScroll: NSViewRepresentable {
    let image: CGImage
    @Binding var zoom: SHPictureZoom
    let inset: CGFloat
    let tap: (() -> Void)?

    func makeNSView(context: Context) -> SHPictureScrollView { SHPictureScrollView() }

    func updateNSView(_ view: SHPictureScrollView, context: Context) {
        view.zoomed = { zoom = $0 }
        view.show(image, zoom: zoom, inset: inset)
    }
}

/// Keeps a document smaller than the view in its middle.
private final class SHCenteringClipView: NSClipView {
    // Looking takes no keyboard: whoever has it when the picture leaves is someone else.
    override var acceptsFirstResponder: Bool { false }

    override func constrainBoundsRect(_ proposed: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposed)
        guard let document = documentView else { return rect }
        if rect.width > document.frame.width { rect.origin.x = (document.frame.width - rect.width) / 2 }
        if rect.height > document.frame.height { rect.origin.y = (document.frame.height - rect.height) / 2 }
        return rect
    }
}

/// The picture itself: a drag pans it, and never moves the window.
private final class SHPictureCanvas: NSImageView {
    private var last: NSPoint?

    override var acceptsFirstResponder: Bool { false }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    var pannable: Bool {
        guard let clip = enclosingScrollView?.contentView else { return false }
        return clip.bounds.width < frame.width - 0.5 || clip.bounds.height < frame.height - 0.5
    }

    override func resetCursorRects() {
        if pannable { addCursorRect(visibleRect, cursor: .openHand) }
    }

    override func mouseDown(with event: NSEvent) {
        guard pannable else { return }
        last = event.locationInWindow
        NSCursor.closedHand.push()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = last, let scroll = enclosingScrollView else { return }
        let next = event.locationInWindow
        last = next
        let scale = max(scroll.magnification, 0.01)
        var origin = scroll.contentView.bounds.origin
        origin.x -= (next.x - start.x) / scale
        // The window's y runs up and this view's down.
        origin.y += (next.y - start.y) / scale
        scroll.contentView.setBoundsOrigin(scroll.contentView.constrainBoundsRect(NSRect(origin: origin, size: scroll.contentView.bounds.size)).origin)
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    override func mouseUp(with event: NSEvent) {
        guard last != nil else { return }
        last = nil
        NSCursor.pop()
    }
}

/// An `NSScrollView` that magnifies one picture: the trackpad pinches and scrolls it as it does any document.
final class SHPictureScrollView: NSScrollView {
    private let canvas = SHPictureCanvas()

    override var acceptsFirstResponder: Bool { false }
    private var picture: CGImage?
    private var zoom: SHPictureZoom = .fit
    private var inset: CGFloat = 0
    private var natural = CGSize.zero
    var zoomed: (SHPictureZoom) -> Void = { _ in }

    override init(frame: NSRect) {
        super.init(frame: frame)
        contentView = SHCenteringClipView()
        contentView.drawsBackground = false
        canvas.imageScaling = .scaleAxesIndependently
        canvas.isEditable = false
        canvas.wantsLayer = true
        documentView = canvas
        drawsBackground = false
        borderType = .noBorder
        hasVerticalScroller = true
        hasHorizontalScroller = true
        autohidesScrollers = true
        scrollerStyle = .overlay
        allowsMagnification = true
        automaticallyAdjustsContentInsets = false
        NotificationCenter.default.addObserver(self, selector: #selector(pinched), name: NSScrollView.didEndLiveMagnifyNotification, object: self)
    }

    required init?(coder: NSCoder) { fatalError("not from a nib") }

    var room: CGSize { CGSize(width: max(1, frame.width - 2 * inset), height: max(1, frame.height - 2 * inset)) }

    /// How large the picture is drawn now (tests read it).
    var shownScale: CGFloat { magnification }
    var pictureSize: CGSize { natural }

    /// Draws `image` at `zoom`. The first drawing is centred; a new zoom or a sharper drawing keeps what is in
    /// the middle there, and a render that changes neither leaves a panned picture alone.
    func show(_ image: CGImage, zoom next: SHPictureZoom, inset: CGFloat) {
        self.inset = inset
        let first = picture == nil
        var next = next
        var changed = next != zoom
        var centre = visibleCentre
        if picture !== image {
            let size = SHPictureZoom.natural(width: image.width, height: image.height)
            let kept = next.replacing(width: natural.width, with: size.width)
            if kept != next {
                next = kept
                // Not during the view update that brought the picture.
                DispatchQueue.main.async { [weak self] in self?.zoomed(kept) }
            }
            if first { centre = CGPoint(x: 0.5, y: 0.5) }
            changed = true
            picture = image
            natural = size
            canvas.image = NSImage(cgImage: image, size: size)
            canvas.setFrameSize(size)
        }
        zoom = next
        if changed { apply(centre: centre) }
    }

    /// What is in the middle of the view, in fractions of the picture.
    private var visibleCentre: CGPoint {
        guard natural.width > 0, natural.height > 0 else { return CGPoint(x: 0.5, y: 0.5) }
        let visible = contentView.bounds
        return CGPoint(x: visible.midX / natural.width, y: visible.midY / natural.height)
    }

    override func setFrameSize(_ size: NSSize) {
        let changed = size != frame.size
        let centre = frame.width <= 0 || frame.height <= 0 ? CGPoint(x: 0.5, y: 0.5) : visibleCentre
        super.setFrameSize(size)
        if changed { apply(centre: centre) }
    }

    @objc private func pinched() {
        zoom = .scaled(magnification)
        decorate()
        zoomed(zoom)
    }

    private func apply(centre: CGPoint) {
        guard picture != nil, frame.width > 0, frame.height > 0 else { return }
        let limits = SHPictureZoom.limits(natural: natural, room: room)
        minMagnification = limits.lowerBound
        maxMagnification = limits.upperBound
        magnification = zoom.scale(natural: natural, room: room)
        let size = contentView.bounds.size
        let origin = NSPoint(x: centre.x * natural.width - size.width / 2, y: centre.y * natural.height - size.height / 2)
        contentView.setBoundsOrigin(contentView.constrainBoundsRect(NSRect(origin: origin, size: size)).origin)
        reflectScrolledClipView(contentView)
        decorate()
    }

    /// A picture whole in the stage is a card with a line round it; one past its edges has neither.
    private func decorate() {
        guard let layer = canvas.layer else { return }
        let scale = max(magnification, 0.01)
        let whole = natural.width * scale <= frame.width + 0.5 && natural.height * scale <= frame.height + 0.5
        layer.cornerRadius = whole ? SHPictureStageMetrics.radius / scale : 0
        layer.masksToBounds = true
        layer.borderWidth = 1 / scale
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer.borderColor = NSColor(Color.sh.lineSubtle).cgColor
        }
        window?.invalidateCursorRects(for: canvas)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        decorate()
    }
}
#else
private struct SHZoomScroll: UIViewRepresentable {
    let image: CGImage
    @Binding var zoom: SHPictureZoom
    let inset: CGFloat
    let tap: (() -> Void)?

    func makeUIView(context: Context) -> SHPictureScrollView { SHPictureScrollView() }

    func updateUIView(_ view: SHPictureScrollView, context: Context) {
        view.zoomed = { zoom = $0 }
        view.tapped = tap
        view.show(image, zoom: zoom, inset: inset)
    }
}

/// A `UIScrollView` that zooms one picture: it pinches and drags as a photo does.
final class SHPictureScrollView: UIScrollView, UIScrollViewDelegate {
    private let canvas = UIImageView()
    private var picture: CGImage?
    private var zoom: SHPictureZoom = .fit
    private var inset: CGFloat = 0
    private var natural = CGSize.zero
    private var laidOut = CGSize.zero
    var zoomed: (SHPictureZoom) -> Void = { _ in }
    var tapped: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        contentInsetAdjustmentBehavior = .never
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = false
        bouncesZoom = true
        backgroundColor = .clear
        addSubview(canvas)
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tap)))
    }

    required init?(coder: NSCoder) { fatalError("not from a nib") }

    private var room: CGSize { CGSize(width: max(1, bounds.width - 2 * inset), height: max(1, bounds.height - 2 * inset)) }

    /// Draws `image` at `zoom`. The first drawing is centred; a new zoom or a sharper drawing keeps what is in
    /// the middle there, and a render that changes neither leaves a panned picture alone.
    func show(_ image: CGImage, zoom next: SHPictureZoom, inset: CGFloat) {
        self.inset = inset
        let first = picture == nil
        var next = next
        var changed = next != zoom
        var centre = visibleCentre
        if picture !== image {
            let size = SHPictureZoom.natural(width: image.width, height: image.height)
            let kept = next.replacing(width: natural.width, with: size.width)
            if kept != next {
                next = kept
                DispatchQueue.main.async { [weak self] in self?.zoomed(kept) }
            }
            if first { centre = CGPoint(x: 0.5, y: 0.5) }
            changed = true
            picture = image
            natural = size
            zoomScale = 1
            canvas.transform = .identity
            canvas.image = UIImage(cgImage: image)
            canvas.frame = CGRect(origin: .zero, size: size)
            contentSize = size
        }
        zoom = next
        if changed { apply(centre: centre) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != laidOut else { return centreContent() }
        let centre = laidOut == .zero ? CGPoint(x: 0.5, y: 0.5) : visibleCentre
        laidOut = bounds.size
        apply(centre: centre)
    }

    /// What is in the middle of the screen, in fractions of the picture.
    private var visibleCentre: CGPoint {
        guard contentSize.width > 0, contentSize.height > 0 else { return CGPoint(x: 0.5, y: 0.5) }
        return CGPoint(x: (contentOffset.x + bounds.width / 2) / contentSize.width,
                       y: (contentOffset.y + bounds.height / 2) / contentSize.height)
    }

    private func apply(centre: CGPoint) {
        guard picture != nil, bounds.width > 0, bounds.height > 0 else { return }
        let limits = SHPictureZoom.limits(natural: natural, room: room)
        minimumZoomScale = limits.lowerBound
        maximumZoomScale = limits.upperBound
        zoomScale = zoom.scale(natural: natural, room: room)
        centreContent()
        let offset = CGPoint(x: centre.x * contentSize.width - bounds.width / 2, y: centre.y * contentSize.height - bounds.height / 2)
        contentOffset = CGPoint(
            x: min(max(offset.x, -contentInset.left), max(-contentInset.left, contentSize.width - bounds.width + contentInset.right)),
            y: min(max(offset.y, -contentInset.top), max(-contentInset.top, contentSize.height - bounds.height + contentInset.bottom)))
    }

    private func centreContent() {
        let x = max(0, (bounds.width - contentSize.width) / 2), y = max(0, (bounds.height - contentSize.height) / 2)
        let next = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
        if contentInset != next { contentInset = next }
    }

    @objc private func tap() { tapped?() }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { canvas }

    func scrollViewDidZoom(_ scrollView: UIScrollView) { centreContent() }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        // Only a finger's pinch moves the zoom off what was chosen.
        guard let state = pinchGestureRecognizer?.state, state == .ended || state == .cancelled || state == .changed else { return }
        zoom = .scaled(scale)
        zoomed(zoom)
    }
}
#endif
