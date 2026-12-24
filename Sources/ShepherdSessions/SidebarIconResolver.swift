import AppKit
import ImageIO
import ShepherdCore
import UniformTypeIdentifiers

/// Used exclusively by the host's serial icon queue. Only small, flattened PNGs leave the owner.
final class SidebarIconResolver: @unchecked Sendable {
    private static let candidates = [
        ".shepherd/icon.png", ".shepherd/icon.svg",
        "favicon.svg", "favicon.ico", "favicon.png",
        "public/favicon.svg", "public/favicon.ico", "public/favicon.png",
        "web/public/favicon.svg", "web/public/favicon.ico", "web/public/favicon.png",
        "app/favicon.ico", "app/favicon.png", "app/icon.svg", "app/icon.png", "app/icon.ico",
        "src/favicon.ico", "src/favicon.svg", "src/app/favicon.ico", "src/app/icon.svg", "src/app/icon.png",
        "assets/icon.svg", "assets/icon.png", "assets/logo.svg", "assets/logo.png", ".idea/icon.svg",
        "Resources/AppIcon.icns", "AppIcon.icns", "web/favicon.png",
        "static/favicon.svg", "static/favicon.ico", "static/favicon.png", "src/lib/assets/favicon.svg",
        "icon.svg", "icon.png", "public/icon.svg", "public/icon.png", "public/apple-touch-icon.png",
        "app/src/main/res/mipmap-xxxhdpi/ic_launcher.png", "android/app/src/main/res/mipmap-xxxhdpi/ic_launcher.png"
    ]
    private struct Entry {
        let stamp: [Int64]
        let png: Data?
    }
    private var cache: [String: Entry] = [:]
    private var missing: [String: ContinuousClock.Instant] = [:]
    /// What `AppIconSearch` found in each folder without an icon at a usual path, looked for again after two minutes.
    private var searched: [String: (until: ContinuousClock.Instant, paths: [String])] = [:]
    /// The spaces whose last icon was the person's choice (`SpaceIconFile`).
    private(set) var chosen: Set<String> = []

    /// Reads every folder on the next pass: an icon was just set or reset.
    func recheck() {
        missing = [:]
        searched = [:]
    }

    func icons(for spaces: [Space], now: ContinuousClock.Instant = .now) -> [String: Data] {
        var next: [String: Entry] = [:], result: [String: Data] = [:]
        var remaining = 192 * 1024
        var retry: [String: ContinuousClock.Instant] = [:]
        var stillSearched = searched.filter { now < $0.value.until }
        chosen = []
        for space in spaces where !space.hidden {
            guard remaining > 0 else { break }
            let folderPath = (space.path as NSString).expandingTildeInPath
            // The user chose this folder, so links on the way to it are followed. Links inside it are not.
            guard folderPath.hasPrefix("/"), !folderPath.utf8.contains(0), let real = realpath(folderPath, nil) else { continue }
            let root = String(cString: real)
            free(real)
            if let deadline = missing[root], now < deadline {
                retry[root] = deadline
                continue
            }
            retry[root] = now.advanced(by: .seconds(10))
            let folder = open(root, O_DIRECTORY | O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY)
            guard folder >= 0 else { continue }
            defer { close(folder) }
            var volume = statfs(), directory = stat()
            guard fstatfs(folder, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0,
                  fstat(folder, &directory) == 0 else { continue }
            // An icon found by search is looked for, and a layered one drawn, again when its time is up: its stamp misses its images.
            let searching = stillSearched[root] == nil
            /// The icon at `path`, or nil when it can't be used. Files come and go between reads, so each is read once.
            func icon(at path: String) -> Data? {
                // One descriptor-relative open rejects even intermediate symlinks. Nonblocking
                // opens let us reject a FIFO without waiting for a writer.
                let fd = openat(folder, path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK | O_NOCTTY)
                guard fd >= 0 else { return nil }
                defer { close(fd) }
                var info = stat()
                guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
                      info.st_dev == directory.st_dev, info.st_nlink == 1,
                      info.st_size > 0, info.st_size <= (path.hasSuffix(".svg") || path.hasSuffix(".json") ? 128 * 1024 : 2 * 1024 * 1024) else { return nil }
                let key = root + "/" + path
                let stamp = [Int64(info.st_dev), Int64(bitPattern: info.st_ino), info.st_size,
                             Int64(info.st_ctimespec.tv_sec), Int64(info.st_ctimespec.tv_nsec),
                             Int64(info.st_mtimespec.tv_sec), Int64(info.st_mtimespec.tv_nsec)]
                let entry: Entry
                if let hit = cache[key], hit.stamp == stamp, !(searching && path.hasSuffix("/icon.json")) {
                    entry = hit
                } else {
                    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
                    guard let data = try? file.read(upToCount: Int(info.st_size)), data.count == info.st_size else { return nil }
                    entry = Entry(stamp: stamp, png: autoreleasepool {
                        path.hasSuffix("/icon.json") ? Self.layered(data, at: path, in: folder) : Self.thumbnail(data, path: path)
                    })
                }
                if next.count < 512 { next[key] = entry }
                return entry.png
            }
            func use(_ png: Data) {
                retry[root] = nil
                guard png.count <= remaining else { return }
                result[space.id.rawValue] = png
                remaining -= png.count
            }
            func first(_ paths: [String]) -> (path: String, png: Data)? {
                for path in paths { if let png = icon(at: path) { return (path, png) } }
                return nil
            }
            if let (path, png) = first(Self.candidates) {
                if path == SpaceIconFile.path { chosen.insert(space.id.rawValue) }
                use(png)
                continue
            }
            guard Self.searches(root) else { continue }
            let paths = stillSearched[root]?.paths ?? AppIconSearch.paths(in: folder)
            if searching { stillSearched[root] = (now.advanced(by: .seconds(120)), paths) }
            if let (_, png) = first(paths) { use(png) }
        }
        missing = retry
        cache = next
        searched = stillSearched
        return result
    }

    static let pixels = 48

    /// The home folder and those above it hold folders macOS asks about, and no project.
    static func searches(_ root: String) -> Bool { !(home + "/").hasPrefix(root == "/" ? root : root + "/") }

    private static let home = NSHomeDirectory().withCString { path in
        guard let real = realpath(path, nil) else { return NSHomeDirectory() }
        defer { free(real) }
        return String(cString: real)
    }

    private static func bitmap(_ pixels: Int) -> CGContext? {
        CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }

    /// An Icon Composer icon, its images read from the `Assets` folder beside `path`.
    private static func layered(_ json: Data, at path: String, in folder: Int32) -> Data? {
        guard let context = bitmap(pixels) else { return nil }
        let assets = (path as NSString).deletingLastPathComponent + "/Assets/"
        let drawn = LayeredIcon.draw(json, in: context, square: CGRect(x: 0, y: 0, width: pixels, height: pixels)) { name in
            let fd = openat(folder, assets + name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK | O_NOCTTY)
            guard fd >= 0 else { return nil }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var info = stat()
            guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size <= 2 * 1024 * 1024 else { return nil }
            return try? file.read(upToCount: 2 * 1024 * 1024)
        }
        return drawn ? png(context, pixels: pixels) : nil
    }

    /// The image at `path` as a square PNG, `pixels` a side.
    static func thumbnail(_ data: Data, path: String, pixels: Int = SidebarIconResolver.pixels) -> Data? {
        let side = CGFloat(pixels)
        let square = CGRect(x: 0, y: 0, width: side, height: side)
        guard let context = bitmap(pixels) else { return nil }
        if path.hasSuffix(".svg") {
            guard let safe = StaticIconSVG.clean(data), let image = NSImage(data: safe) else { return nil }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            image.draw(in: square)
            NSGraphicsContext.restoreGraphicsState()
        } else {
            let expected: UTType
            switch (path as NSString).pathExtension {
            case "png" where data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]): expected = .png
            case "ico" where data.starts(with: [0, 0, 1, 0]): expected = .ico
            case "icns" where data.starts(with: "icns".utf8): expected = .icns
            default: return nil
            }
            guard let src = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
                  CGImageSourceGetType(src) as String? == expected.identifier,
                  (1...64).contains(CGImageSourceGetCount(src)) else { return nil }
            var best: (index: Int, edge: Int)?
            for index in 0..<CGImageSourceGetCount(src) {
                guard let props = CGImageSourceCopyPropertiesAtIndex(src, index, nil) as? [CFString: Any],
                      let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
                      (1...4096).contains(w), (1...4096).contains(h) else { continue }
                let edge = max(w, h)
                if let best, best.edge >= pixels ? (edge < pixels || edge >= best.edge) : edge <= best.edge { continue }
                best = (index, edge)
            }
            let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: pixels,
                           kCGImageSourceShouldCacheImmediately: true] as CFDictionary
            guard let best, let image = CGImageSourceCreateThumbnailAtIndex(src, best.index, options) else { return nil }
            let scale = side / CGFloat(max(image.width, image.height))
            let w = CGFloat(image.width) * scale, h = CGFloat(image.height) * scale
            context.draw(image, in: CGRect(x: (side - w) / 2, y: (side - h) / 2, width: w, height: h))
        }
        return png(context, pixels: pixels)
    }

    private static func png(_ context: CGContext, pixels: Int) -> Data? {
        // A valid but empty drawing shouldn't displace a usable lower-priority icon.
        guard let bytes = context.data?.assumingMemoryBound(to: UInt8.self),
              (0..<pixels).contains(where: { y in
                  (0..<pixels).contains { x in bytes[y * context.bytesPerRow + x * 4 + 3] != 0 }
              }) else { return nil }
        let output = NSMutableData()
        guard let image = context.makeImage(), let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }
}
