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
    private var transformDepth: Int?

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
        var limit = 65536.0
        if key == "transform" {
            guard transformDepth == nil, let operation = scanner.scanCharacters(from: .letters),
                  ["translate", "rotate", "scale", "matrix"].contains(operation), scanner.scanString("(") != nil else { return false }
            transformDepth = depth
            if operation == "scale" || operation == "matrix" { limit = 1024 }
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
            if key == "transform", scanner.scanString(")") != nil { return scanner.isAtEnd && (1...6).contains(numbers) }
            guard let number = scanner.scanDouble(), number.isFinite, abs(number) <= limit else { return false }
            numbers += 1
            if key == "viewBox", numbers > 2, number < 1 { return false }
            if key != "viewBox" && key != "points" && key != "d" && key != "transform" {
                _ = scanner.scanString("px") ?? scanner.scanString("%")
                return scanner.isAtEnd
            }
        }
        return key == "viewBox" ? numbers == 4 : key != "transform" && numbers > 0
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
        if transformDepth == depth { transformDepth = nil }
    }
}

enum StaticIconSVG {
    static func clean(_ data: Data) -> Data? {
        guard data.count <= 128 * 1024, !data.contains(0), let source = String(data: data, encoding: .utf8) else { return nil }
        // Editors sign their files with comments. Anything else after "<!" is a doctype or an entity.
        let xml = source.replacingOccurrences(of: "(?s)<!--.*?-->", with: "", options: .regularExpression)
        guard !xml.contains("<!"), !xml.contains("&") else { return nil }
        let parser = XMLParser(data: Data(xml.utf8))
        let drawing = IconDrawing()
        parser.delegate = drawing
        parser.externalEntityResolvingPolicy = .never
        guard parser.parse(), parser.parserError == nil else { return nil }
        return Data(drawing.drawing.utf8)
    }
}
