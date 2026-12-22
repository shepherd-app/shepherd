import Foundation
@testable import ShepherdSessions
import Testing

struct StaticIconSVGTests {
    /// Typed apart from the macro: inside it the compiler gives up on the long literals.
    private static let refused: [String] = [
        "<svg viewBox='0 0 1e88 12'/>", "<svg><path d='M0 0L1e600 1'/></svg>",
        "<svg><g transform='scale(1000)'><g transform='scale(1000)'/></g></svg>",
        ["<svg><path d='M0 0", String(repeating: "L1 1", count: 2048), "'/></svg>"].joined(),
        "<svg onload='run()'><rect/></svg>", "<svg><script>run()</script></svg>",
        "<svg><image href='https://example.invalid/icon.png'/></svg>",
        "<svg><path fill='url(file:///tmp/image)'/></svg>", "<svg><use href='#loop'/></svg>",
        "<svg><style>@import 'theme.css'</style></svg>",
        "<<!-- -->!DOCTYPE svg []><svg><rect/></svg>",
        "<!DOCTYPE svg [<!ENTITY x SYSTEM 'file:///tmp/icon'>]><svg>&x;</svg>",
        ["<svg>", String(repeating: "<g>", count: 30), String(repeating: "</g>", count: 30), "</svg>"].joined(),
        ["<svg>", String(repeating: "<path/>", count: 513), "</svg>"].joined(),
        ["<svg>", String(repeating: " ", count: 131072), "</svg>"].joined()
    ]

    @Test(arguments: refused)
    func rejectsActiveOrOversizedDrawings(_ xml: String) {
        #expect(StaticIconSVG.clean(Data(xml.utf8)) == nil)
    }

    /// What Figma, Illustrator and SVGO write around an ordinary logo.
    @Test(arguments: [
        "<!-- Generator: Editor -->\n<svg version='1.1' xml:space='preserve' viewBox='0 0 24 24'><path d='M1 1h4v4Zm8 0h4v4zM2-3.5.5 1e-2z'/></svg>",
        "<svg viewBox='0 0 24 24' fill='none'><path class='a' data-name='b' fill-rule='evenodd' clip-rule='evenodd' d='M1 1L5 5' fill='#fff'/></svg>"
    ])
    func keepsLogosAsEditorsExportThem(_ xml: String) throws {
        let text = String(decoding: try #require(StaticIconSVG.clean(Data(xml.utf8))), as: UTF8.self)
        #expect(text.contains("<path") && !text.contains("clip-rule") && !text.contains("class"))
    }

    @Test func rebuildsOnlyDrawingCommandsAtThumbnailSize() throws {
        let xml = "<?xml version='1.0'?><svg width='512' height='512'><path d='M1 1L5 5' fill='red'/></svg>"
        let result = try #require(StaticIconSVG.clean(Data(xml.utf8)))
        let text = String(decoding: result, as: UTF8.self)
        #expect(text.contains("width=\"48\" height=\"48\""))
        #expect(text.contains("M1 1L5 5"))
        #expect(!text.contains("<?xml"))
    }
}
