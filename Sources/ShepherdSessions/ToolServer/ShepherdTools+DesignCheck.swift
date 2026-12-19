import Foundation

/// design_check: the colors and px sizes in a board that no token names (`shepherd-design.ts`). The tokens are an installed design
/// system's, or else the CSS custom properties the project's stylesheets declare.
extension ShepherdTools {
    /// What a board's values are checked against.
    struct DesignTokens {
        /// Normalized hex (#rrggbb or #rrggbbaa) and the custom property that declares it, in the order read.
        var colors: [(hex: String, name: String)] = []
        /// A px size and the custom property that declares it, in the order read.
        var sizes: [(px: Double, name: String)] = []
        var files: [String] = []
        var count = 0
        /// An installed design system's tokens, or the project's own custom properties.
        var system: Bool

        func color(_ hex: String) -> String? { colors.first { $0.hex == hex }?.name }
        func hasColor(_ hex: String) -> Bool { colors.contains { $0.hex == hex } }
        func hasSize(_ px: Double) -> Bool { sizes.contains { $0.px == px } }
        mutating func addColor(_ hex: String, _ name: String) { if !hasColor(hex) { colors.append((hex, name)) } }
        mutating func addSize(_ px: Double, _ name: String) { if !hasSize(px) { sizes.append((px, name)) } }
    }

    /// One value a board holds that the tokens do not name: where it is, and the token nearest to it.
    struct DesignFinding {
        var value: String
        var count: Int
        /// The board's lines it is on, first to last.
        var lines: [Int]
        var nearest: String?
    }

    struct DesignCheck {
        var path: String
        var colors: [DesignFinding]
        var sizes: [DesignFinding]
    }

    private static let skippedFolders: Set<String> = [
        "node_modules", ".git", ".build", "build", "dist", "out", "DerivedData", "Pods", ".next", ".nuxt",
        "coverage", ".swiftpm", "vendor", "Vendor", "target", ".venv", "venv", "__pycache__",
    ]
    private static let maxWalked = 5_000, maxCSSFiles = 200, maxCSSBytes = 1_000_000

    private static let hexPattern = #"(^|[^&A-Za-z0-9_#])#([0-9a-fA-F]{8}|[0-9a-fA-F]{6}|[0-9a-fA-F]{3,4})(?![0-9A-Za-z_-])"#
    private static let sizedPattern = #"(?:^|[;{\s"'])((?:font-size|gap|row-gap|column-gap|padding(?:-[a-z]+)?|margin(?:-[a-z]+)?|border(?:-[a-z]+)*-radius|letter-spacing)\s*:\s*)([^;"'}]+)"#

    /// The matches of a fixed pattern in all of `string`; a pattern that did not compile would fail every test.
    private static func matches(_ pattern: String, _ options: NSRegularExpression.Options = [], in string: String) -> [NSTextCheckingResult] {
        (try? NSRegularExpression(pattern: pattern, options: options))?.matches(in: string, range: NSRange(location: 0, length: (string as NSString).length)) ?? []
    }

    private static func text(_ source: NSString, _ range: NSRange) -> String { range.location == NSNotFound ? "" : source.substring(with: range) }

    static func normalizeHex(_ raw: String) -> String {
        var hex = raw.lowercased()
        if hex.count <= 4 { hex = hex.map { "\($0)\($0)" }.joined() }
        if hex.count == 8 && hex.hasSuffix("ff") { hex = String(hex.prefix(6)) }
        return "#" + hex
    }

    /// `#4f46e5` as a color token's value is, or nil for what is not a hex color.
    private static func hexOf(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("#"), [4, 5, 7, 9].contains(trimmed.count), trimmed.dropFirst().allSatisfy(\.isHexDigit) else { return nil }
        return normalizeHex(String(trimmed.dropFirst()))
    }

    /// A token's name as a board writes it: a custom property stays one; `bg.canvas` reads `--bg-canvas`.
    private static func cssName(_ name: String) -> String {
        if name.hasPrefix("--") { return name }
        let dashed = name.replacingOccurrences(of: #"[^A-Za-z0-9_]+"#, with: "-", options: .regularExpression)
        return "--" + dashed.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    /// What design_check checks against when the design has systems installed: their tokens.
    static func systemTokens(_ installed: [[String: Any]]) -> DesignTokens {
        var tokens = DesignTokens(system: true)
        for system in installed {
            let read = system["tokens"] as? [String: Any] ?? [:]
            if let file = system["tokensFile"] as? String, !file.isEmpty { tokens.files.append(file) }
            for color in objects(read["colors"]) {
                tokens.count += 1
                for value in [color["value"], color["dark"]] {
                    if let value = value as? String, let hex = hexOf(value) { tokens.addColor(hex, cssName(scalarText(color["name"]))) }
                }
            }
            var sized: [(String, Double?)] = []
            for step in objects(read["spacing"]) + objects(read["radii"]) { sized.append((scalarText(step["name"]), number(step["px"]))) }
            for style in objects(read["type"]) { sized.append(("\(scalarText(style["name"])) text", number(style["size"]))) }
            for (name, px) in sized {
                tokens.count += 1
                if let px { tokens.addSize(abs(px), cssName(name)) }
            }
        }
        return tokens
    }

    /// CSS custom properties declared anywhere in the project's stylesheets (bounded walk).
    static func collectTokens(_ cwd: String) -> DesignTokens {
        var tokens = DesignTokens(system: false)
        var stack: [(String, Int)] = [(cwd, 0)]
        var walked = 0
        let manager = FileManager.default
        while let (directory, depth) = stack.popLast(), walked < maxWalked, tokens.files.count < maxCSSFiles {
            guard let names = try? manager.contentsOfDirectory(atPath: directory) else { continue }
            for name in names.sorted(by: { $0.localizedCompare($1) == .orderedAscending }) {
                walked += 1
                let full = (directory as NSString).appendingPathComponent(name)
                guard let type = (try? manager.attributesOfItem(atPath: full))?[.type] as? FileAttributeType else { continue }
                if type == .typeDirectory {
                    if depth < 6, !name.hasPrefix("."), !skippedFolders.contains(name) { stack.append((full, depth + 1)) }
                } else if type == .typeRegular, name.range(of: #"\.(css|scss|less)$"#, options: [.regularExpression, .caseInsensitive]) != nil {
                    guard let size = (try? manager.attributesOfItem(atPath: full))?[.size] as? Int, size <= maxCSSBytes,
                          let data = manager.contents(atPath: full), let css = String(data: data, encoding: .utf8) else { continue }
                    if readTokens(css, into: &tokens) > 0 { tokens.files.append(relativePath(full, from: cwd)) }
                }
            }
        }
        return tokens
    }

    private static func relativePath(_ path: String, from base: String) -> String {
        let prefix = base.hasSuffix("/") ? base : base + "/"
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
    }

    /// Declares the custom properties of `css` as tokens, and answers how many it found.
    static func readTokens(_ css: String, into tokens: inout DesignTokens) -> Int {
        let source = css as NSString
        var found = 0
        for match in matches(#"(--[A-Za-z0-9_-]+)\s*:\s*([^;{}]+)"#, in: css) {
            let name = text(source, match.range(at: 1)), value = text(source, match.range(at: 2)) as NSString
            found += 1
            tokens.count += 1
            for hex in matches(hexPattern, in: value as String) {
                tokens.addColor(normalizeHex(text(value, hex.range(at: 2))), name)
            }
            for size in matches(#"(-?[0-9]*\.?[0-9]+)(px|rem)\b"#, in: value as String) {
                let px = abs((Double(text(value, size.range(at: 1))) ?? 0) * (text(value, size.range(at: 2)) == "rem" ? 16 : 1))
                tokens.addSize(px, name)
            }
        }
        return found
    }

    /// Where a board says a color or a size: style attributes, <style> and script blocks, data-props, SVG paint.
    private static func styledRegions(_ source: String) -> [(text: String, at: Int)] {
        let whole = source as NSString
        var regions: [(String, Int)] = []
        for pattern in [#"\sstyle\s*=\s*"([^"]*)""#, #"\sstyle\s*=\s*'([^']*)'"#, #"<style\b[^>]*>([\s\S]*?)</style>"#, #"<script\b[^>]*>([\s\S]*?)</script>"#,
                        #"\sdata-props\s*=\s*'([^']*)'"#, #"\s(?:fill|stroke|stop-color|flood-color|lighting-color|color)\s*=\s*"([^"]*)""#] {
            for match in matches(pattern, .caseInsensitive, in: source) {
                regions.append((text(whole, match.range(at: 1)), match.range(at: 1).location))
            }
        }
        return regions
    }

    /// The colors and px sizes in a board's styled text that the tokens do not name.
    static func checkBoard(_ source: String, _ tokens: DesignTokens) -> (colors: [DesignFinding], sizes: [DesignFinding]) {
        let whole = source as NSString
        var starts = [0]
        var at = 0
        while at < whole.length {
            let found = whole.range(of: "\n", range: NSRange(location: at, length: whole.length - at))
            if found.location == NSNotFound { break }
            starts.append(found.location + 1)
            at = found.location + 1
        }
        func line(_ offset: Int) -> Int {
            var low = 0, high = starts.count - 1
            while low < high {
                let mid = (low + high + 1) >> 1
                if starts[mid] <= offset { low = mid } else { high = mid - 1 }
            }
            return low + 1
        }
        var colors: [(String, [Int])] = []
        var sizes: [(Double, [Int])] = []
        for region in styledRegions(source) {
            let words = region.text as NSString
            for match in matches(hexPattern, in: region.text) {
                let color = normalizeHex(text(words, match.range(at: 2)))
                guard !tokens.hasColor(color) else { continue }
                let position = line(region.at + match.range.location + match.range(at: 1).length)
                if let index = colors.firstIndex(where: { $0.0 == color }) { colors[index].1.append(position) } else { colors.append((color, [position])) }
            }
            if tokens.sizes.isEmpty { continue }
            for match in matches(sizedPattern, .caseInsensitive, in: region.text) {
                let value = text(words, match.range(at: 2)) as NSString
                if value.contains("{{") { continue }
                let valueAt = region.at + match.range.location + match.range.length - value.length
                for size in matches(#"(-?[0-9]*\.?[0-9]+)px\b"#, in: value as String) {
                    let px = abs(Double(text(value, size.range(at: 1))) ?? 0)
                    if px <= 1 || tokens.hasSize(px) { continue }
                    let position = line(valueAt + size.range.location)
                    if let index = sizes.firstIndex(where: { $0.0 == px }) { sizes[index].1.append(position) } else { sizes.append((px, [position])) }
                }
            }
        }
        func finding(_ value: String, _ lines: [Int], _ nearest: String?) -> DesignFinding {
            DesignFinding(value: value, count: lines.count, lines: Array(Set(lines)).sorted(), nearest: nearest)
        }
        return (colors.map { finding($0.0, $0.1, nearestColor($0.0, tokens)) },
                sizes.sorted { $0.0 < $1.0 }.map { finding("\(numberText($0.0))px", $0.1, nearestSize($0.0, tokens)) })
    }

    private static func rgb(_ hex: String) -> [Double] {
        [1, 3, 5].map { at in Double(Int(String(Array(hex)[at..<at + 2]), radix: 16) ?? 0) }
    }

    private static func nearestColor(_ hex: String, _ tokens: DesignTokens) -> String? {
        var best: String?
        var distance = Double.infinity
        let a = rgb(hex)
        for (color, name) in tokens.colors {
            let b = rgb(color)
            let d = (a[0] - b[0]) * (a[0] - b[0]) + (a[1] - b[1]) * (a[1] - b[1]) + (a[2] - b[2]) * (a[2] - b[2])
            if d < distance { distance = d; best = "\(name) \(color)" }
        }
        return best
    }

    private static func nearestSize(_ px: Double, _ tokens: DesignTokens) -> String? {
        var best: String?
        var distance = Double.infinity
        for (size, name) in tokens.sizes where abs(size - px) < distance {
            distance = abs(size - px)
            best = "\(name) \(numberText(size))px"
        }
        return best
    }

    /// The findings that were not in the baseline: values it did not hold on the same board.
    static func newValues(_ findings: [DesignCheck], baseline: [String: Set<String>]) -> [DesignCheck] {
        findings.map { finding in
            let known = baseline[finding.path] ?? []
            return DesignCheck(path: finding.path, colors: finding.colors.filter { !known.contains("color:" + $0.value) },
                               sizes: finding.sizes.filter { !known.contains("size:" + $0.value) })
        }
    }

    static func checkReport(_ findings: [DesignCheck], _ tokens: DesignTokens, system: String) -> String {
        let boards = "\(findings.count) board\(findings.count == 1 ? "" : "s")"
        if tokens.count == 0 {
            return "Checked without a design system · no tokens found\n"
                + "No CSS custom properties are declared in this project's stylesheets, so \(boards) had nothing to be checked "
                + "against. Keep one small palette and scale, declared once as custom properties in each board's <helmet> style."
        }
        let total = findings.reduce(0) { $0 + $1.colors.count + $1.sizes.count }
        let files = tokens.files.prefix(5).joined(separator: ", ") + (tokens.files.count > 5 ? " and \(tokens.files.count - 5) more" : "")
        var lines = [
            "Checked against \(system) · \(total) off-system value\(total == 1 ? "" : "s")",
            tokens.system ? "\(boards) against the design system's \(tokens.count) tokens in \(files)."
                : "\(boards) against \(tokens.count) custom properties in \(files).",
        ]
        if tokens.sizes.isEmpty { lines.append("Sizes were not checked: the tokens declare no px or rem sizes.") }
        // Token names come from the project's or the system's files: the findings are fenced as data.
        var off: [String] = []
        for finding in findings {
            let found = finding.colors + finding.sizes
            if found.isEmpty { continue }
            off.append("\(finding.path):")
            for item in found.prefix(20) {
                let where_ = item.lines.isEmpty ? "" : " · \(finding.path):\(item.lines.prefix(6).map(String.init).joined(separator: ", "))\(item.lines.count > 6 ? ", …" : "")"
                off.append("- \(item.value) ×\(item.count)\(where_)\(item.nearest.map { " (nearest \(designLine($0, 120)))" } ?? "")")
            }
            if found.count > 20 { off.append("- … and \(found.count - 20) more") }
        }
        if !off.isEmpty { lines.append(fenced(off.joined(separator: "\n"))) }
        return lines.joined(separator: "\n")
    }
}
