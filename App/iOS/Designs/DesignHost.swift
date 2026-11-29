import SwiftUI
import UIKit
import DesignSurfaceKit
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI

// The one file of the iOS app that imports DesignSurfaceKit (as DesignHost.swift is on the Mac):
// boards render here, on the phone, from the files each host served by hash; never on the host.
//
// At most two web views live at once: the board on screen
// (`DesignLiveBoard`), and one off-screen renderer that draws thumbnails and exports one board at
// a time (`DesignRendering`).

/// An element a tap on a board named, as the board's bridge measured it (board points).
struct DesignPick: Equatable {
    var tid: Int
    var path: [Int]
    var rect: CGRect
    var kind: DesignElementKind
    var label: String?
    var name: String?
    var noun: String

    /// The selection tag's words: "card · Checkout funnel".
    var tag: String { [noun, name ?? label].compactMap { $0 }.joined(separator: " · ") }

    fileprivate init(_ hit: DesignHit) {
        tid = hit.tid
        path = hit.path
        rect = hit.rect
        kind = hit.kind
        label = hit.label
        name = hit.name
        noun = hit.noun
    }
}

/// What Export makes of a board.
enum DesignExportFormat: String, CaseIterable, Identifiable {
    case png, pdf
    var id: String { rawValue }
    var title: String { self == .png ? "Image (PNG)" : "PDF" }
}

/// Every design's sandbox on this phone, and the one off-screen renderer that draws boards into
/// images (the Designs tiles, the Boards sheet) and exports them, one board at a time.
@MainActor
final class DesignRendering {
    static let shared = DesignRendering()

    /// Web views alive now: the board on screen and the renderer's, never more than two.
    private(set) var liveViews = 0 {
        didSet { peakLiveViews = max(peakLiveViews, liveViews) }
    }
    /// The most web views alive at once since launch (a fixture checks the cap).
    private(set) var peakLiveViews = 0
    static let liveCap = 2

    private var surfaces: [HostDesignRef: DesignSurface] = [:]
    private var forgottenHosts: Set<UUID> = []
    private var images: [String: UIImage] = [:]
    private var imageOrder: [String] = []
    private var busy = false
    private var drawings: [String: Drawing] = [:]
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private lazy var stage = RenderStage()

    /// Thumbnails kept in memory, the oldest given up first.
    static let imageBudget = 48

    /// Boards drawn into images and kept now.
    var renderedImages: Int { images.count }

    #if DEBUG
    /// Per-renderer drawing seam; fixtures still exercise the real queue, cache and forget fence.
    var drawForTesting: ((HostDesignRef, DesignPath, String) async -> UIImage?)?
    var imageBytesForTesting: Int {
        images.values.reduce(0) { $0 + ($1.cgImage.map { $0.bytesPerRow * $0.height } ?? 0) }
    }
    #endif

    func surface(_ ref: HostDesignRef, source: RemoteDesignSource) -> DesignSurface {
        if let surface = surfaces[ref] { return surface }
        let surface = DesignSurface(designID: ref.design, source: source)
        if !forgottenHosts.contains(ref.host) { surfaces[ref] = surface }
        return surface
    }

    func forget(host: UUID) {
        forgottenHosts.insert(host)
        for (ref, surface) in surfaces where ref.host == host { PadDesignRendering.shared.rasterizer.discard(surface: surface) }
        surfaces = surfaces.filter { $0.key.host != host }
        images = images.filter { !$0.key.hasPrefix(host.uuidString + "/") }
        imageOrder.removeAll { $0.hasPrefix(host.uuidString + "/") }
        DesignPictures.cache.removeAll()
    }

    /// Forgets the sandboxes and images of designs no host lists any more.
    func prune(keeping live: Set<HostDesignRef>) {
        for (ref, surface) in surfaces where !live.contains(ref) {
            PadDesignRendering.shared.rasterizer.discard(surface: surface)
            surfaces[ref] = nil
        }
    }

    fileprivate func opened() { liveViews += 1 }
    fileprivate func closed() { liveViews -= 1 }

    /// The board drawn as an image `width` points wide, from the cache while what it reads holds: its own hash
    /// and its design-system files and imported pieces (`BoardDependencies`). A design this phone has not
    /// synced (a Designs tile) names `revision`, its files' revision, instead, which moves with any file.
    func image(_ ref: HostDesignRef, source: RemoteDesignSource, path: DesignPath, sha256: String, size: CGSize,
               width: CGFloat, revision: UInt64? = nil) async -> UIImage? {
        guard !forgottenHosts.contains(ref.host) else { return nil }
        let synced = source.index?.snapshot.revision
        let digests = await Task.detached(priority: .userInitiated) { source.dependencyDigests() }.value
        // The digests are of the files as last synced: right unless the caller knows a newer revision.
        let current = revision == nil || revision == synced
        let dependencies = (current ? digests?[path] : nil) ?? revision.map { "r\($0)" }
        let key = "\(ref.host.uuidString)/\(ref.design.rawValue)/\(path.rawValue)/\(sha256)/\(Int(width))/\(dependencies ?? "-")"
        if let image = images[key] { return image }
        // Drawn before (and not changed since): read back from disk, without waiting for the renderer's turn.
        let shown = min(width, size.width)
        let picture = dependencies.map { DesignPictures.key(content: sha256, dependencies: $0, board: size, width: shown) }
        if let picture, DesignPictures.cache.contains(picture), let cg = await DesignPictures.load(picture) {
            guard !Task.isCancelled, !forgottenHosts.contains(ref.host) else { return nil }
            let image = UIImage(cgImage: cg, scale: max(1, shown > 0 ? CGFloat(cg.width) / shown : 1), orientation: .up)
            remember(image, key)
            return image
        }
        // Drawn by the app's shared rasterizer, as the iPad's boards are (`PadDesignRasterizer`): as many boards at once as the device's
        // web view budget allows beside the live board (`DesignRenderBudget`: memory, heat, Low Power Mode), each in a reused web view.
        let rendered: UIImage?
        #if DEBUG
        if let drawForTesting {
            rendered = await exclusively {
                // A tile scrolled away while it waited its turn draws nothing: no web view for it.
                guard !Task.isCancelled, !self.forgottenHosts.contains(ref.host) else { return nil }
                return await drawForTesting(ref, path, sha256)
            }
        } else {
            rendered = await rasterize(key, ref, source: source, path: path, size: size, width: shown, picture: picture, revision: revision ?? synced)
        }
        #else
        rendered = await rasterize(key, ref, source: source, path: path, size: size, width: shown, picture: picture, revision: revision ?? synced)
        #endif
        guard !forgottenHosts.contains(ref.host) else { return nil }
        if let rendered { remember(rendered, key) }
        return rendered
    }

    /// The board as a PNG (twice its size) or PDF file for the share sheet, drawn at zoom 1.
    func export(_ ref: HostDesignRef, source: RemoteDesignSource, path: DesignPath, board: DesignIndex.Board, name: String,
                format: DesignExportFormat) async throws -> URL {
        let size = CGSize(width: board.w, height: board.h)
        let data: Data = try await exclusivelyThrowing {
            let view = self.makeView(ref, source: source, path: path, size: size)
            defer { self.release(view) }
            try await Self.load(view)
            switch format {
            case .png: return try DesignImageFile.png(try await view.image(scale: 2))
            case .pdf: return try await view.pdf(DesignPrint.of(board))
            }
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("design-export", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(DesignExportNames.fileName(name) + (format == .png ? "@2x.png" : ".pdf"))
        try data.write(to: url, options: .atomic)
        return url
    }

    // MARK: The renderer

    func refreshWindow() { stage.attach() }

    private func makeView(_ ref: HostDesignRef, source: RemoteDesignSource, path: DesignPath, size: CGSize) -> DesignBoardView {
        let view = DesignBoardView(surface: surface(ref, source: source), board: path, size: size)
        opened()
        stage.add(view)
        return view
    }

    private func release(_ view: DesignBoardView) {
        view.removeFromSuperview()
        closed()
    }

    /// A board drawn through the shared rasterizer, its image as the tile shows it. One draw per board however many tiles ask for it: each
    /// asker waits for it, and one that is cancelled (its tile scrolled away) stops waiting; a draw nobody waits for any more is not made.
    private func rasterize(_ key: String, _ ref: HostDesignRef, source: RemoteDesignSource, path: DesignPath, size: CGSize, width: CGFloat,
                           picture: BoardPictureKey?, revision: UInt64?) async -> UIImage? {
        guard !Task.isCancelled else { return nil }
        let surface = surface(ref, source: source)
        let waiter = UUID()
        let image: CGImage? = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<CGImage?, Never>) in
                if let drawing = drawings[key] {
                    drawing.waiters[waiter] = continuation
                    return
                }
                let drawing = Drawing()
                drawing.waiters[waiter] = continuation
                drawings[key] = drawing
                PadDesignRendering.shared.rasterizer.enqueue(PadDesignRasterizer.Job(
                    key: "board/" + key, surface: surface, path: path, size: size, width: width, picture: picture,
                    // Kept only if the files it read are the ones its key names (a design that changed meanwhile draws again). A tile's key
                    // names the revision it was asked at; drawing it synced the design, so the files are at that revision now.
                    keep: { source.index?.snapshot.revision == revision },
                    wanted: { [weak self, weak drawing] in
                        if let drawing, !drawing.waiters.isEmpty, self?.forgottenHosts.contains(ref.host) == false { return true }
                        if self?.drawings[key] === drawing { self?.drawings[key] = nil }
                        return false
                    },
                    done: { [weak self] image in
                        guard let drawing = self?.drawings[key] else { return }
                        self?.drawings[key] = nil
                        for continuation in drawing.waiters.values { continuation.resume(returning: image) }
                        drawing.waiters = [:]
                    }))
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let drawing = self?.drawings[key], let continuation = drawing.waiters.removeValue(forKey: waiter) else { return }
                continuation.resume(returning: nil)
            }
        }
        guard let image else { return nil }
        return UIImage(cgImage: image, scale: max(1, image.width > 0 ? CGFloat(image.width) / min(width, size.width) : 1), orientation: .up)
    }

    private final class Drawing {
        var waiters: [UUID: CheckedContinuation<CGImage?, Never>] = [:]
    }

    /// Loads a board, giving up after a while: a board that never draws leaves its tile blank.
    fileprivate static func load(_ view: DesignBoardView) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor in _ = try await view.load() }
            group.addTask {
                try await Task.sleep(for: .seconds(12))
                throw DesignBoardError.loadFailed("timed out")
            }
            defer { group.cancelAll() }
            try await group.next()
        }
    }

    /// One board at a time through the renderer.
    private func exclusively<T>(_ body: @MainActor () async -> T) async -> T {
        await acquire()
        defer { releaseTurn() }
        return await body()
    }

    private func exclusivelyThrowing<T>(_ body: @MainActor () async throws -> T) async throws -> T {
        await acquire()
        defer { releaseTurn() }
        return try await body()
    }

    private func acquire() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    private func releaseTurn() {
        if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() }
    }

    private func remember(_ image: UIImage, _ key: String) {
        images[key] = image
        imageOrder.append(key)
        while imageOrder.count > Self.imageBudget { images[imageOrder.removeFirst()] = nil }
    }
}

/// Where the renderer's web view sits while it draws: inside the app's window (WebKit draws only
/// there), in a one-point corner that clips it, behind everything and out of touch and VoiceOver.
@MainActor
private final class RenderStage {
    private var container: UIView?

    func add(_ view: UIView) {
        if container == nil {
            let stage = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
            stage.clipsToBounds = true
            stage.isUserInteractionEnabled = false
            stage.accessibilityElementsHidden = true
            container = stage
        }
        attach()
        view.frame.origin = .zero
        container?.addSubview(view)
    }

    func attach() {
        guard let container, let window = DesignRenderAnchor.window, container.window !== window else { return }
        window.insertSubview(container, at: 0)
    }
}

/// The shared off-screen renderers may draw in any foreground Shepherd window. Each root
/// supplies its own window and phase, rather than searching process-wide scene state. When Duo
/// folds shut, move even a render already in flight out of the scene that went into the background.
struct DesignRenderAnchor: UIViewRepresentable {
    @Environment(\.scenePhase) private var phase
    private static let anchors = NSHashTable<Anchor>.weakObjects()
    private static weak var current: UIWindow?

    static var window: UIWindow? {
        let mounted = anchors.allObjects.filter { $0.window != nil }
        let active = mounted.filter { $0.phase == .active }
        let candidates = active.isEmpty ? mounted.filter { $0.phase == .inactive } : active
        current = candidates.first(where: { $0.window === current })?.window ?? candidates.first?.window
        return current
    }

    private static func refresh() {
        DesignRendering.shared.refreshWindow()
        PadDesignStage.shared.attach()
    }

    func makeUIView(context: Context) -> Anchor { Anchor() }

    func updateUIView(_ view: Anchor, context: Context) {
        view.phase = phase
        Self.refresh()
    }

    final class Anchor: UIView {
        var phase: ScenePhase = .background

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { anchors.remove(self) } else { anchors.add(self) }
            refresh()
        }
    }
}

/// The one board on screen, live: it lays the board out at its own size, scaled to the canvas's zoom, answers what an
/// element under a tap is and where a comment's element is now, and takes a new source in place
/// when the host's copy changes.
@MainActor
@Observable
final class DesignLiveBoard {
    let ref: HostDesignRef
    let path: DesignPath
    let size: CGSize
    private(set) var booted = false
    private(set) var failure: String?
    /// Moves each time the board redraws (booted, reloaded), so pins measure again.
    private(set) var drawn = 0
    /// Play: the board takes touches itself (its links, its controls), as the iPad's presented board does.
    var playing = false {
        didSet { view?.isUserInteractionEnabled = playing }
    }
    /// A link on the board while playing: another board of the design.
    @ObservationIgnored var linked: ((DesignPath) -> Void)?

    @ObservationIgnored private var view: DesignBoardView?
    @ObservationIgnored private let source: RemoteDesignSource

    init(ref: HostDesignRef, path: DesignPath, size: CGSize, source: RemoteDesignSource) {
        self.ref = ref
        self.path = path
        self.size = size
        self.source = source
    }

    /// Makes the web view and loads the board (once).
    fileprivate func attach() -> DesignBoardView {
        if let view { return view }
        let made = DesignBoardView(surface: DesignRendering.shared.surface(ref, source: source), board: path, size: size)
        made.isUserInteractionEnabled = playing
        made.onEvent = { [weak self] event in
            guard let self else { return }
            switch event {
            case .link(let target):
                if self.playing { self.linked?(target) }
            case .terminated:
                self.booted = false
                Task { await self.load() }
            case .resized:
                self.drawn += 1
            default:
                break
            }
        }
        view = made
        DesignRendering.shared.opened()
        Task { await load() }
        return made
    }

    /// Gives up the web view (the screen left, or showed another board).
    func close() {
        guard let view else { return }
        view.removeFromSuperview()
        self.view = nil
        booted = false
        DesignRendering.shared.closed()
    }

    private func load() async {
        guard let view else { return }
        do {
            try await DesignRendering.load(view)
            booted = true
            failure = nil
            drawn += 1
        } catch {
            failure = "This board didn't draw."
        }
    }

    /// Takes the host's new copy of the board in place (no reload, no blank frame).
    func reload() async {
        guard let view, booted, let text = try? await source.source(path) else { return }
        if (try? await view.replaceSource(text)) != nil { drawn += 1 }
    }

    func zoom(_ zoom: CGFloat) {
        view?.zoom = zoom
    }

    /// The element under `point` (board points), or nil.
    func pick(at point: CGPoint) async -> DesignPick? {
        guard booted, let hit = await view?.hitTest(at: point) else { return nil }
        return DesignPick(hit)
    }

    /// Where element `tid` is drawn now, or nil.
    func rect(tid: Int) async -> CGRect? {
        guard booted else { return nil }
        return await view?.element(tid: tid)?.rect
    }

    // Tweak's previews on the live board (`DesignTweakPreviews`, through the board screen).
    func previewStyle(_ changes: [Int: [String: String?]]) async -> Bool {
        guard booted, let view else { return false }
        return await view.previewStyle(changes) > 0
    }

    func previewProps(_ json: String) async -> Bool {
        guard booted, let view else { return false }
        return await view.previewProps(json)
    }

    func endPreview() async {
        guard booted else { return }
        await view?.endPreview()
    }
}

/// A live board in SwiftUI, at `zoom` (points per board point).
struct DesignLiveBoardView: UIViewRepresentable {
    let board: DesignLiveBoard
    let zoom: CGFloat

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        container.isUserInteractionEnabled = false
        container.clipsToBounds = true
        let view = board.attach()
        container.addSubview(view)
        return container
    }

    func updateUIView(_ container: UIView, context: Context) {
        board.zoom(zoom)
        container.isUserInteractionEnabled = board.playing
    }

    static func dismantleUIView(_ container: UIView, coordinator: ()) {
        container.subviews.forEach { $0.removeFromSuperview() }
    }
}

/// A board drawn as an image (a tile, the Boards sheet), rendered off screen and cached by hash,
/// `shown` points big at `alignment` in whatever frame it gets, on the board's own background
/// (its top-leading pixel) where it doesn't fill that frame.
struct DesignBoardImage: View {
    let ref: HostDesignRef
    let source: RemoteDesignSource?
    let path: DesignPath
    let sha256: String
    let size: CGSize
    let shown: CGSize
    var alignment: Alignment = .topLeading
    /// The design's files' revision: a board's picture is drawn again when a design-system file it reads changes.
    var revision: UInt64?
    @State private var image: UIImage?

    var body: some View {
        // The tile's own size, whatever the board's: a phone board taller than its tile keeps its top, the rest cut off.
        Color.clear
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: alignment) {
                ZStack(alignment: alignment) {
                    if let image {
                        // The picture fades in over the tile's grey: a white board popping in at once reads as a flash.
                        ZStack(alignment: alignment) {
                            Color(uiColor: DesignRendering.edgeColor(image))
                            Image(uiImage: image).resizable().interpolation(.high)
                                .frame(width: shown.width, height: shown.height)
                        }
                        .transition(.opacity)
                    }
                }
                .shAnimation(.content, value: image != nil)
            }
            .clipped()
            // The source is part of the id: a tile that had none when it first appeared draws once it has one.
            .task(id: sha256 + "/\(Int(shown.width))/\(revision ?? 0)/\(source != nil)") {
                guard let source, size.width > 0, size.height > 0 else { return }
                // A draw that fails (the web view's process ended, the board didn't boot in time) is tried again a moment later:
                // the tile would otherwise stay empty until the board changed. A cancelled draw leaves the picture as it was.
                for attempt in 0..<Self.attempts {
                    let drawn = await DesignRendering.shared.image(ref, source: source, path: path, sha256: sha256, size: size,
                                                                   width: shown.width, revision: revision)
                    if Task.isCancelled { return }
                    if let drawn { image = drawn; return }
                    guard attempt + 1 < Self.attempts, (try? await Task.sleep(for: .seconds(2))) != nil else { return }
                }
            }
            .accessibilityHidden(true)
    }

    /// Draws tried for a tile before it is left empty.
    private static let attempts = 3
}

extension DesignRendering {
    /// A board's own background: the color of its top-leading pixel.
    static func edgeColor(_ image: UIImage) -> UIColor {
        guard let cg = image.cgImage,
              let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let corner = cg.cropping(to: CGRect(x: 0, y: 0, width: 1, height: 1)) else { return .clear }
        context.draw(corner, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        guard let data = context.data?.assumingMemoryBound(to: UInt8.self) else { return .clear }
        return UIColor(red: CGFloat(data[0]) / 255, green: CGFloat(data[1]) / 255, blue: CGFloat(data[2]) / 255,
                       alpha: CGFloat(data[3]) / 255)
    }
}
