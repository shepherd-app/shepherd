import Foundation

/// Rebuild a small static drawing, never hand repository XML to an image renderer.
/// No entities, links, CSS, embedded documents, filters, fonts or recursive references.
private final class IconDrawing: NSObject, XMLParserDelegate {
    private static let shapes: Set<String> = ["g", "path", "rect", "circle", "ellipse", "line", "polygon", "polyline"]
    private static let attributes: Set<String> = [
        "viewBox", "preserveAspectRatio", "d", "points", "transform", "fill", "fill-rule", "fill-opacity", "opacity",
        "stroke", "stroke-width", "stroke-linejoin", "stroke-linecap", "stroke-opacity", "stroke-miterlimit",
        "x", "y", "x1", "x2", "y1", "y2", "cx", "cy", "r", "rx", "ry", "width", "height", "color"
    ]
    /// Say nothing about the drawing (no style sheet survives for `class`, no clip path for `clip-rule`): left out, not refused.
    private static let ignored: Set<String> = ["id", "role", "version", "baseProfile", "class", "clip-rule", "xml:space"]
    private static let characters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.,+-#%() \t\n\r")
    private var remainingTokens = 4096
    /// Where each transform now in force began. One inside another only where the caller allows it: their scales multiply.
    private var transforms: [(depth: Int, scale: Double)] = []
    private let transformLimit: Int
    private(set) var size: CGSize?

    init(transformLimit: Int) { self.transformLimit = transformLimit }

    // Bound numeric work as well as XML size: one path can contain thousands of curves.
    private func valid(_ value: String, for key: String) -> Bool {
        switch key {
        case "fill", "stroke", "color", "fill-rule", "stroke-linejoin", "stroke-linecap", "preserveAspectRatio":
            return value.utf8.count <= 64 && !value.lowercased().contains("url")
        default: break
        }
        let scanner = Scanner(string: value)
        scanner.locale = Locale(identifier: "en_US_POSIX")
        scanner.charactersToBeSkipped = .whitespacesAndNewlines.union(CharacterSet(charactersIn: ","))
        let limit = 65536.0
        if key == "transform" {
            // One element may hold a list of them where nesting is allowed.
            repeat {
                guard transform(scanner) else { return false }
            } while !scanner.isAtEnd && transformLimit > 1
            return scanner.isAtEnd
        }
        var numbers = 0
        while !scanner.isAtEnd {
            remainingTokens -= 1
            guard remainingTokens >= 0 else { return false }
            if key == "d", let command = scanner.scanCharacters(from: CharacterSet(charactersIn: "MmZzLlHhVvCcSsQqTtAa")) {
                // "Zm" and the like: commands in a row, each one counted.
                remainingTokens -= command.count - 1
                continue
            }
            guard let number = scanner.scanDouble(), number.isFinite, abs(number) <= limit else { return false }
            numbers += 1
            if key == "viewBox", numbers > 2, number < 1 { return false }
            if key != "viewBox" && key != "points" && key != "d" {
                _ = scanner.scanString("px") ?? scanner.scanString("%")
                return scanner.isAtEnd
            }
        }
        return key == "viewBox" ? numbers == 4 : numbers > 0
    }

    /// One `translate(…)`, `rotate(…)`, `scale(…)` or `matrix(…)`, held until its element ends. What the held ones scale by together
    /// is bounded as one alone is.
    private func transform(_ scanner: Scanner) -> Bool {
        guard transforms.count < transformLimit, let operation = scanner.scanCharacters(from: .letters),
              ["translate", "rotate", "scale", "matrix"].contains(operation), scanner.scanString("(") != nil else { return false }
        let scales = operation == "scale" || operation == "matrix"
        var largest = 1.0, numbers = 0
        while scanner.scanString(")") == nil {
            remainingTokens -= 1
            guard remainingTokens >= 0, numbers < 6, let number = scanner.scanDouble(), number.isFinite, abs(number) <= (scales ? 1024 : 65536) else { return false }
            if scales { largest = max(largest, abs(number)) }
            numbers += 1
        }
        transforms.append((depth, largest))
        return numbers > 0 && (transformLimit == 1 || transforms.reduce(1) { $0 * $1.scale } <= 1024 * 1024)
    }

    private var depth = 0
    private var count = 0
    var drawing = ""

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                attributes attrs: [String: String]) {
        count += 1
        guard count <= 512, depth < 24, depth == 0 ? name == "svg" : Self.shapes.contains(name) else { return parser.abortParsing() }
        drawing += "<" + name
        if depth == 0 {
            let side = SidebarIconResolver.pixels
            drawing += " xmlns=\"http://www.w3.org/2000/svg\" width=\"\(side)\" height=\"\(side)\""
            if attrs["viewBox"] == nil {
                let width = Double(attrs["width"] ?? "") ?? Double(side)
                let height = Double(attrs["height"] ?? "") ?? Double(side)
                guard (0.01...8192).contains(width), (0.01...8192).contains(height) else { return parser.abortParsing() }
                drawing += " viewBox=\"0 0 \(width) \(height)\""
                size = CGSize(width: width, height: height)
            } else if let box = attrs["viewBox"]?.split(whereSeparator: { " ,\t\n".contains($0) }).compactMap({ Double($0) }), box.count == 4 {
                size = CGSize(width: box[2], height: box[3])
            }
        }
        for (key, value) in attrs {
            if Self.ignored.contains(key) || key.hasPrefix("xmlns") || key.hasPrefix("aria-") || key.hasPrefix("data-") { continue }
            if depth == 0 && (key == "width" || key == "height") { continue }
            guard Self.attributes.contains(key), value.unicodeScalars.allSatisfy(Self.characters.contains),
                  valid(value, for: key) else { return parser.abortParsing() }
            drawing += " \(key)=\"\(value)\""
        }
        drawing += ">"
        depth += 1
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        drawing += "</\(name)>"
        depth -= 1
        while transforms.last?.depth == depth { transforms.removeLast() }
    }
}

enum StaticIconSVG {
    static func clean(_ data: Data) -> Data? { drawing(data, transformLimit: 1)?.0 }

    /// The drawing with its own size, for an app icon's layer: those nest several transforms.
    static func sized(_ data: Data) -> (Data, CGSize)? {
        guard let (safe, size) = drawing(data, transformLimit: 8), let size, (1...8192).contains(size.width), (1...8192).contains(size.height) else { return nil }
        return (safe, size)
    }

    private static func drawing(_ data: Data, transformLimit: Int) -> (Data, CGSize?)? {
        guard data.count <= 128 * 1024, !data.contains(0), let source = String(data: data, encoding: .utf8) else { return nil }
        // Editors sign their files with comments. Anything else after "<!" is a doctype or an entity.
        let xml = source.replacingOccurrences(of: "(?s)<!--.*?-->", with: "", options: .regularExpression)
        guard !xml.contains("<!"), !xml.contains("&") else { return nil }
        let parser = XMLParser(data: Data(xml.utf8))
        let drawing = IconDrawing(transformLimit: transformLimit)
        parser.delegate = drawing
        parser.externalEntityResolvingPolicy = .never
        guard parser.parse(), parser.parserError == nil else { return nil }
        return (Data(drawing.drawing.utf8), drawing.size)
    }
}
