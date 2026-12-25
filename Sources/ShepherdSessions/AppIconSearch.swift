import AppKit
import ImageIO

/// Finds the icon a project keeps outside the usual web paths: an Xcode app's (`.icon`, `.appiconset`) or a nested site's favicon.
/// Reads through descriptors relative to the project's folder, never following a link.
enum AppIconSearch {
    private static let depth = 4
    /// Every folder read counts, an asset catalog's too.
    /// ponytail: a repository with more folders than this near its top may keep its icon past the end; `.shepherd/icon.png` names it.
    private static let folderLimit = 400
    private static let skipped: Set<String> = [
        "node_modules", "vendor", "pods", "carthage", "build", "dist", "out", "target", "deriveddata", "third_party",
        "library", "test", "tests", "testdata", "fixtures", "examples", "docs", "venv",
    ]

    /// Paths worth reading, best first: an app's own icon before a site's, then the shallowest.
    static func paths(in root: Int32) -> [String] {
        var found: [(rank: Int, depth: Int, path: String)] = []
        var folders = [""], level = 0, left = folderLimit
        var volume = stat()
        guard fstat(root, &volume) == 0 else { return [] }
        /// Nothing once the limit is spent, or on another volume: a network one may never answer.
        func entries(of folder: String) -> [(name: String, isFolder: Bool)] {
            guard left > 0 else { return [] }
            left -= 1
            var info = stat()
            guard folder.isEmpty || fstatat(root, folder, &info, AT_SYMLINK_NOFOLLOW) == 0 && info.st_dev == volume.st_dev else { return [] }
            return Self.entries(of: folder, in: root)
        }
        while !folders.isEmpty, level < depth {
            var next: [String] = []
            for folder in folders {
                for (name, isFolder) in entries(of: folder) {
                    let path = folder.isEmpty ? name : folder + "/" + name
                    if isFolder {
                        if name.hasSuffix(".icon") {
                            found.append((name == "AppIcon.icon" ? 0 : 1, level, path + "/icon.json"))
                        } else if name.hasSuffix(".xcassets") {
                            for (set, isSet) in entries(of: path) where isSet && set.hasSuffix(".appiconset") {
                                found += images(of: path + "/" + set, among: entries(of: path + "/" + set), in: root)
                                    .map { (set == "AppIcon.appiconset" ? 2 : 3, level, $0) }
                            }
                        } else if !name.hasPrefix("."), !name.contains("."), !skipped.contains(name.lowercased()) {
                            next.append(path)
                        }
                    } else if let rank = ["favicon.svg", "favicon.png", "favicon.ico"].firstIndex(of: name) {
                        found.append((4 + rank, level, path))
                    }
                }
            }
            folders = next
            level += 1
        }
        // The sort keeps an icon set's own order.
        return found.enumerated().sorted { ($0.element.rank, $0.element.depth, $0.offset) < ($1.element.rank, $1.element.depth, $1.offset) }
            .prefix(8).map(\.element.path)
    }

    /// An icon set's largest images, without the ones drawn for dark or tinted Home Screens.
    private static func images(of set: String, among entries: [(name: String, isFolder: Bool)], in root: Int32) -> [String] {
        entries.compactMap { name, isFolder -> (String, Int64)? in
            let lowered = name.lowercased()
            guard !isFolder, lowered.hasSuffix(".png"), !lowered.contains("dark"), !lowered.contains("tinted") else { return nil }
            var info = stat()
            guard fstatat(root, set + "/" + name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_size <= 2 * 1024 * 1024 else { return nil }
            return (set + "/" + name, info.st_size)
        }
        .sorted { $0.1 > $1.1 }.prefix(2).map(\.0)
    }

    private static func entries(of folder: String, in root: Int32) -> [(name: String, isFolder: Bool)] {
        let fd = openat(root, folder.isEmpty ? "." : folder, O_DIRECTORY | O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { return [] }
        guard let stream = fdopendir(fd) else { close(fd); return [] }
        defer { closedir(stream) }
        var all: [(String, Bool)] = []
        while let entry = readdir(stream), all.count < 1000 {
            let kind = Int32(entry.pointee.d_type)
            guard kind == DT_DIR || kind == DT_REG else { continue }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if name != ".", name != ".." { all.append((name, kind == DT_DIR)) }
        }
        return all.sorted { $0.0 < $1.0 }
    }
}

/// An Icon Composer icon (`.icon`) drawn flat: its background and layers in their default appearance, without glass or shadows.
enum LayeredIcon {
    private static let canvas: CGFloat = 1024

    /// Draws `json` into `square`. `asset` reads a file of the icon's `Assets` folder. False when nothing in it can be drawn.
    static func draw(_ json: Data, in context: CGContext, square: CGRect, asset: (String) -> Data?) -> Bool {
        guard let icon = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any],
              let groups = icon["groups"] as? [[String: Any]] else { return false }
        context.saveGState()
        defer { context.restoreGState() }
        context.scaleBy(x: square.width / canvas, y: square.height / canvas)
        let whole = CGRect(x: 0, y: 0, width: canvas, height: canvas)
        // The file is square; the system rounds it wherever an app shows.
        context.addPath(CGPath(roundedRect: whole, cornerWidth: canvas * 0.225, cornerHeight: canvas * 0.225, transform: nil))
        context.clip()
        paint(fill(of: icon) ?? [.white], in: whole, context)
        var drawn = false, left = 16
        // The first group and layer are the topmost.
        for group in groups.reversed() where group["hidden"] as? Bool != true {
            for layer in ((group["layers"] as? [[String: Any]]) ?? []).reversed() where layer["hidden"] as? Bool != true && left > 0 {
                left -= 1
                guard let name = layer["image-name"] as? String, !name.contains("/"), let data = asset(name),
                      let (image, size) = picture(data, name: name) else { continue }
                let outer = place(CGRect(x: (canvas - size.width) / 2, y: (canvas - size.height) / 2, width: size.width, height: size.height), layer)
                let rect = place(outer, group)
                context.beginTransparencyLayer(auxiliaryInfo: nil)
                context.setAlpha(1)
                context.draw(image, in: rect)
                if let colors = fill(of: layer) {
                    context.setBlendMode(.sourceIn)
                    paint(colors, in: rect, context)
                }
                context.endTransparencyLayer()
                drawn = true
            }
        }
        return drawn
    }

    private static func place(_ rect: CGRect, _ item: [String: Any]) -> CGRect {
        guard let position = item["position"] as? [String: Any] else { return rect }
        let scale = min(max((position["scale"] as? Double) ?? 1, 0.01), 16)
        let move = (position["translation-in-points"] as? [Double]) ?? []
        let (x, y) = move.count == 2 ? (min(max(move[0], -canvas), canvas), min(max(move[1], -canvas), canvas)) : (0, 0)
        let center = CGPoint(x: canvas / 2 + (rect.midX - canvas / 2) * scale + x, y: canvas / 2 + (rect.midY - canvas / 2) * scale - y)
        return CGRect(x: center.x - rect.width * scale / 2, y: center.y - rect.height * scale / 2, width: rect.width * scale, height: rect.height * scale)
    }

    /// The default appearance's colors, top to bottom; nil draws the image's own.
    private static func fill(of item: [String: Any]) -> [NSColor]? {
        let value = item["fill"] ?? (item["fill-specializations"] as? [[String: Any]])?.first { $0["appearance"] == nil }?["value"]
        guard let value = value as? [String: Any] else { return nil }
        let words = (value["linear-gradient"] as? [String]) ?? [value["solid"], value["automatic-gradient"]].compactMap { $0 as? String }
        let colors = words.prefix(2).compactMap(color)
        return colors.isEmpty ? nil : colors
    }

    private static func color(_ text: String) -> NSColor? {
        let parts = text.split(separator: ":", maxSplits: 1)
        guard parts.count == 2 else { return nil }
        let numbers = parts[1].split(separator: ",").compactMap { Double($0) }.map { min(max($0, 0), 1) }
        if numbers.count == 4 {
            return parts[0].contains("p3") ? NSColor(displayP3Red: numbers[0], green: numbers[1], blue: numbers[2], alpha: numbers[3])
                : NSColor(srgbRed: numbers[0], green: numbers[1], blue: numbers[2], alpha: numbers[3])
        }
        return numbers.count == 2 ? NSColor(srgbRed: numbers[0], green: numbers[0], blue: numbers[0], alpha: numbers[1]) : nil
    }

    private static func paint(_ colors: [NSColor], in rect: CGRect, _ context: CGContext) {
        guard colors.count == 2, let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors.map(\.cgColor) as CFArray, locations: nil) else {
            context.setFillColor(colors[0].cgColor)
            context.fill(rect)
            return
        }
        context.saveGState()
        context.clip(to: rect)
        context.drawLinearGradient(gradient, start: CGPoint(x: rect.midX, y: rect.maxY), end: CGPoint(x: rect.midX, y: rect.minY), options: [])
        context.restoreGState()
    }

    /// A layer's image, and the size it takes on the canvas.
    private static func picture(_ data: Data, name: String) -> (CGImage, CGSize)? {
        if name.lowercased().hasSuffix(".svg") {
            guard let (safe, size) = StaticIconSVG.sized(data), let image = NSImage(data: safe) else { return nil }
            let edge = 192.0, scale = edge / max(size.width, size.height)
            let width = max(1, Int((size.width * scale).rounded())), height = max(1, Int((size.height * scale).rounded()))
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            // Render into an explicit CGContext instead of `NSImage.cgImage(forProposedRect:context:nil)`: querying a nil
            // context connects the headless host to LaunchServices/WindowServer as a second Foreground app in the Dock,
            // which also causes LaunchServices error -600 ("is no longer open") when relaunching after an update.
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            image.draw(in: CGRect(x: 0, y: 0, width: width, height: height))
            NSGraphicsContext.restoreGraphicsState()
            guard let picture = context.makeImage() else { return nil }
            return (picture, size)
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetType(source) as String? == "public.png",
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int, let height = info[kCGImagePropertyPixelHeight] as? Int,
              (1...4096).contains(width), (1...4096).contains(height),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 192,
              ] as CFDictionary) else { return nil }
        return (image, CGSize(width: width, height: height))
    }
}
