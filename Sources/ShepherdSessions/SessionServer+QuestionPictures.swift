import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import ShepherdCore
import ShepherdProtocol
import UniformTypeIdentifiers

// Pictures of a question's options (AskPics): `ask_user` names a design's board (cropped, in board
// CSS px) or an image file for each option. The host draws each once when the question arrives,
// crops and fits it, and keeps it with the open question (`RPCThreadState.questionPictureData`),
// served to the Mac and the iPhone and iPad like a thread image. A picture that can't be drawn
// (no such design or board, no app to draw it, an unreadable file, a path outside the places
// `questionPictureRoots` allows) leaves its option without one.

/// One option's picture as `ask_user` sends it: a board, or an absolute image path.
struct QuestionPictureSpec: Decodable, Equatable, Sendable {
    var design: String?
    var board: String?
    /// x, y, width, height in board CSS px (image px for a file).
    var crop: [Double]?
    var path: String?
}

/// A drawn picture: PNG bytes within the thread's image limits.
struct QuestionPictureDrawn: Equatable, Sendable {
    var png: Data
    var width: Int
    var height: Int
    var sha256: String
    var source: QuestionPreviewSource?
}

/// Host-only. Keep the recipe, not a second bitmap, and refuse changed source bytes or CSS geometry.
struct QuestionPreviewSource: Equatable, Sendable {
    let spec: QuestionPictureSpec
    let cssWidth: Double?
    let digest: Data
    var cssHeight: Double?
    var boardRevision: UInt64?
}

enum QuestionPictures {
    static func parseCrop(_ suffix: String) -> [Double]? {
        guard suffix.range(of: #"^@[0-9]{1,6}(?:\.[0-9]+)?(?:,[0-9]{1,6}(?:\.[0-9]+)?){3}\z"#,
                           options: .regularExpression) != nil else { return nil }
        let box = suffix.dropFirst().split(separator: ",").compactMap { Double($0) }
        return validCrop(box) ? box : nil
    }

    private static func validCrop(_ box: [Double]) -> Bool {
        box.count == 4 && box.allSatisfy { $0.isFinite && $0 >= 0 && $0 < 1_000_000 }
            && box[2] > 0 && box[3] > 0
    }

    /// The longest side a picture keeps: enough for the dock's closer look at 2x.
    static let longestSide = 1600
    /// The most an image file may be before it is read.
    static let maxFileBytes = 40 * 1024 * 1024
    /// The most pixels a source may say it has (its header, read before anything is decoded): a small file can
    /// claim a picture of gigabytes.
    static let maxSourcePixels = 64_000_000
    /// The longest side a source is decoded at (a thumbnail of it): what one picture can hold in memory.
    static let decodeLongestSide = 4096

    /// `data` (any image ImageIO reads) cropped to `crop` and fitted to `longestSide`, as PNG. `cssWidth`:
    /// the board's width in CSS px, so a crop in CSS px lands on the picture's pixels; nil for pixels. A source
    /// whose header says more than `maxPixels` is refused before it is decoded; one past `decodeLongestSide` is
    /// decoded down to it.
    static func prepare(_ data: Data, crop: [Double]?, cssWidth: Double?, cssHeight: Double? = nil, maxPixels: Int = maxSourcePixels,
                        preview: Bool = false) -> QuestionPictureDrawn? {
        guard data.count <= maxFileBytes, let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let sourceWidth = properties[kCGImagePropertyPixelWidth] as? Int, let sourceHeight = properties[kCGImagePropertyPixelHeight] as? Int,
              sourceWidth > 0, sourceHeight > 0, sourceWidth.multipliedReportingOverflow(by: sourceHeight).overflow == false,
              sourceWidth * sourceHeight <= maxPixels else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: min(max(sourceWidth, sourceHeight), decodeLongestSide),
            kCGImageSourceCreateThumbnailWithTransform: false,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard var image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        if let crop {
            let width = cssWidth ?? Double(sourceWidth)
            let height = cssHeight ?? width * Double(sourceHeight) / Double(sourceWidth)
            guard validCrop(crop), width.isFinite, height.isFinite,
                  cssHeight == nil || width * Double(sourceHeight) == height * Double(sourceWidth),
                  crop[0] < width, crop[1] < height,
                  crop[2] <= width - crop[0], crop[3] <= height - crop[1] else { return nil }
            // Round inward. Even a subpixel or failed cut must never expose the source.
            let sx = Double(image.width) / width, sy = Double(image.height) / height
            let x = ceil(crop[0] * sx), y = ceil(crop[1] * sy)
            let w = floor((crop[0] + crop[2]) * sx) - x
            let h = floor((crop[1] + crop[3]) * sy) - y
            guard w >= 1, h >= 1, let cut = image.cropping(to: CGRect(x: x, y: y, width: w, height: h)) else { return nil }
            image = cut
        }
        let byteLimit = preview ? NativeQuestionPreview.maxBytes : NativeImage.maxBytes
        var side = preview ? min(NativeQuestionPreview.longestSide, max(image.width, image.height)) : longestSide
        while side >= (preview ? 1 : 200) {
            guard let fitted = fit(image, longest: side), let png = encode(fitted) else { return nil }
            if png.count <= byteLimit, NativeImage.fitsPixelBound(width: fitted.width, height: fitted.height) {
                let hash = SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined()
                return QuestionPictureDrawn(png: png, width: fitted.width, height: fitted.height, sha256: hash)
            }
            side = side * 2 / 3
        }
        return nil
    }

    /// `path` with its symlinks and `..` resolved, when it is inside one of `roots` (themselves resolved): the
    /// places an agent may show a picture from. Nil for anything else, or a path that doesn't exist.
    static func allowedPath(_ path: String, roots: [String]) -> String? {
        guard path.hasPrefix("/"), let resolved = realPath(path) else { return nil }
        for root in roots {
            guard let base = realPath(root) else { continue }
            let prefix = base.hasSuffix("/") ? base : base + "/"
            if resolved.hasPrefix(prefix) { return resolved }
        }
        return nil
    }

    /// The canonical path (`realpath(3)`: symlinks, `.`, `..`, and `/tmp` → `/private/tmp`); nil when it doesn't exist.
    static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func fit(_ image: CGImage, longest: Int) -> CGImage? {
        let largest = max(image.width, image.height)
        guard largest > longest else { return image }
        let width = max(1, image.width * longest / largest)
        let height = max(1, image.height * longest / largest)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    private static func encode(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}

extension SessionServer {
    /// Draws each spec's picture, one at a time, and answers them by option number (from 1). `folders`: the
    /// thread's own folders (its pi's cwd, its pane's, its worktree), where image paths may point.
    func drawQuestionPictures(_ specs: [QuestionPictureSpec?], folders: [String],
                              done: @escaping @Sendable ([Int: QuestionPictureDrawn]) -> Void) {
        Task { [weak self] in
            var drawn: [Int: QuestionPictureDrawn] = [:]
            guard let self else { return done(drawn) }
            let roots = self.questionPictureRoots(folders)
            for (index, spec) in specs.enumerated() {
                guard let spec else { continue }
                if let picture = await self.drawQuestionPicture(spec, roots: roots) { drawn[index + 1] = picture }
            }
            done(drawn)
        }
    }

    /// Where an image path may be: the thread's folders, Shepherd's captures, each design's exports, and the
    /// system's temporary folders. Anything else (the user's Pictures, another project, a symlink out of these)
    /// gets no picture.
    func questionPictureRoots(_ folders: [String]) -> [String] {
        var roots = folders
        roots.append(ShepherdPaths.capturesDirectory().path)
        roots += state.designs.compactMap { designs.folder(for: $0.id)?.appendingPathComponent("exports").path }
        roots += ["/tmp", NSTemporaryDirectory()]
        return roots
    }

    func drawQuestionPreview(_ source: QuestionPreviewSource, folders: [String],
                             done: @escaping @Sendable (QuestionPictureDrawn?) -> Void) {
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return done(nil) }
            done(await self.drawQuestionPicture(source.spec, roots: self.questionPictureRoots(folders), preview: source))
        }
    }

    private func drawQuestionPicture(_ spec: QuestionPictureSpec, roots: [String],
                                     preview: QuestionPreviewSource? = nil) async -> QuestionPictureDrawn? {
        func prepare(_ data: Data, frame: DesignIndex.Board? = nil, revision: UInt64? = nil) -> QuestionPictureDrawn? {
            let source = QuestionPreviewSource(spec: spec, cssWidth: frame?.w, digest: Data(SHA256.hash(data: data)),
                                               cssHeight: frame?.h, boardRevision: revision)
            guard preview == nil || preview == source else { return nil }
            var drawn = QuestionPictures.prepare(data, crop: spec.crop, cssWidth: frame?.w, cssHeight: frame?.h, preview: preview != nil)
            // The agent controls the trailer. Keep only bounded recipes for an open dialog.
            if preview == nil, (spec.path?.utf8.count ?? 0) <= 4096, (spec.crop?.count ?? 0) <= 4 {
                drawn?.source = source
            }
            return drawn
        }
        if let design = spec.design, let board = spec.board {
            let designID = DesignID(rawValue: design)
            guard let result = try? await renderBoardFrame(designID, request: .init(path: board, scale: 2),
                                                          deadline: preview == nil ? nil : 8, forCrop: spec.crop != nil),
                  spec.crop == nil || result.frame != nil,
                  result.rendered.image.data.utf8.count <= (QuestionPictures.maxFileBytes + 2) / 3 * 4,
                  let data = Data(base64Encoded: result.rendered.image.data) else { return nil }
            return prepare(data, frame: result.frame, revision: result.revision)
        }
        // An image file the agent named, only from the places above (resolved first), never a folder or something
        // too large to read.
        guard let raw = spec.path, let path = QuestionPictures.allowedPath(raw, roots: roots) else { return nil }
        // Don't follow a replacement symlink between realpath and open, or read unbounded growth.
        let fd = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              (1...off_t(QuestionPictures.maxFileBytes)).contains(info.st_size),
              let data = try? file.read(upToCount: QuestionPictures.maxFileBytes + 1),
              data.count == info.st_size else { return nil }
        return prepare(data)
    }
}
