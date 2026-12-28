import ShepherdRemote
import ShepherdUI
import SwiftUI

/// A skill's name with a search's matches in lantern.
@MainActor public func skillName(_ name: String, matching query: String) -> AttributedString {
    var text = AttributedString(name)
    text.foregroundColor = Color.sh.textPrimary
    for range in DirectoryPresentation.matches(of: query, in: name) {
        guard let lower = AttributedString.Index(range.lowerBound, within: text),
              let upper = AttributedString.Index(range.upperBound, within: text) else { continue }
        text[lower..<upper].foregroundColor = Color.sh.lanternText
    }
    return text
}

/// One line of a previewed SKILL.md, highlighted once when the file arrives.
public struct SkillPreviewLine: Identifiable, Equatable {
    public let number: Int
    public let text: AttributedString

    public var id: Int { number }

    /// The file's lines, at most `limit` of them, with the instructions editor's highlighting.
    @MainActor
    public static func lines(_ text: String, limit: Int = 400, headingFont: Font? = nil) -> [SkillPreviewLine] {
        SHRenderProbe.tick("skills.previewFormat")
        let sh = Color.sh
        return InstructionsText.lines(text).prefix(limit).enumerated().map { index, line in
            var styled = AttributedString(line)
            styled.foregroundColor = sh.textSecondary
            for span in InstructionsText.highlight(line: line) {
                let utf16 = line.utf16
                let start = utf16.index(utf16.startIndex, offsetBy: span.range.lowerBound, limitedBy: utf16.endIndex) ?? utf16.endIndex
                let end = utf16.index(utf16.startIndex, offsetBy: span.range.upperBound, limitedBy: utf16.endIndex) ?? utf16.endIndex
                guard let lower = AttributedString.Index(start, within: styled),
                      let upper = AttributedString.Index(end, within: styled), lower < upper else { continue }
                switch span.role {
                case .headingMarker: styled[lower..<upper].foregroundColor = sh.textTertiary
                case .heading:
                    styled[lower..<upper].foregroundColor = sh.textPrimary
                    if let headingFont { styled[lower..<upper].font = headingFont }
                case .bullet: styled[lower..<upper].foregroundColor = sh.lanternText
                case .code: styled[lower..<upper].foregroundColor = sh.synString
                }
            }
            return SkillPreviewLine(number: index + 1, text: styled)
        }
    }
}
