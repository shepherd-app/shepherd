import Foundation
import ShepherdProtocol
import Testing
@testable import ShepherdSessions

/// What the host hands a design agent's helpers beside each relayed tool (`HostChildren+DesignRelay`) is what pi's design and
/// children extensions hand them: the one-line summaries read from the `shepherd-design.ts` Shepherd ships, and pi's words
/// for a picture a helper's model can't view.
@Suite("Design relay words")
struct DesignRelayWordsTests {
    /// Every relayed tool's summary comes from the shipped extension, word for word: a summary the extension writes in a
    /// form the host can't read, or changes, fails here rather than drifting.
    @Test func eachRelayedToolsSummaryIsTheDesignExtensionsOwn() throws {
        let source = DesignExtension.extensionSource
        let snippets = HostChildren.relayedSnippets
        #expect(Set(snippets.keys) == Set(ChildProfiles.designRelayedTools), "every relayed tool, and nothing else, has its summary")
        for tool in ChildProfiles.designRelayedTools {
            let words = try #require(snippets[tool], "\(tool) has no promptSnippet the host can read")
            #expect(!words.isEmpty)
            // The tool's own definition holds it, as one string literal.
            let literal = String(decoding: try JSONEncoder().encode(words), as: UTF8.self).replacingOccurrences(of: "\\/", with: "/")
            let definition = try #require(source.range(of: "name: \"\(tool)\","), "\(tool) is defined in shepherd-design.ts")
            let after = source[definition.upperBound...]
            let next = after.firstRange(of: #/\n\s*name: "[a-z_]+",/#)?.lowerBound ?? after.endIndex
            #expect(after[..<next].contains("promptSnippet: \(literal)"), "\(tool): \(words)")
        }
        #expect(snippets["board_render"] != nil && HostChildren.relayedSnippets["comment_reply"] == nil)
    }

    /// A tool's summary is its own: one without any never takes the next tool's, and a literal's escapes are read as JS reads them.
    @Test func aSummaryIsReadFromItsOwnToolsDefinitionOnly() {
        let source = """
            defineTool({
              name: "board_write",
              label: "Write Board",
              description: "A description with promptSnippet: \\"not this\\"",
              parameters: Type.Object({ name: Type.String() }),
            });
            defineTool({
              name: "board_edit",
              promptSnippet: "Change \\"one\\" board \\u2014 edits",
            });
            """
        let snippets = HostChildren.promptSnippets(in: source, tools: ["board_write", "board_edit"])
        #expect(snippets == ["board_edit": "Change \"one\" board \u{2014} edits"])
    }

    /// pi's `pictureForModel`: a model Kestrel's list says can't view images gets the words and pi's note in place of the
    /// picture; one that can, or that the list doesn't name, gets the result as it is.
    @Test func aPictureReachesOnlyAModelThatCanViewIt() {
        let result: [ToolContent] = [.text("A.dc.html · 390×844"), .image(data: "iVBORw0KGgo=", mimeType: "image/png")]
        let listing = ModelListing(models: ["fixture/plain", "fixture/sees"], defaultModel: nil, withoutImages: ["fixture/plain"])
        #expect(HostChildren.pictureForModel(result, model: "fixture/plain", listing: listing)
                == [.text("A.dc.html · 390×844"), .text(HostChildren.pictureWithheld)])
        #expect(HostChildren.pictureForModel(result, model: "fixture/sees", listing: listing) == result)
        #expect(HostChildren.pictureForModel(result, model: "other/unlisted", listing: listing) == result)
        #expect(HostChildren.pictureForModel(result, model: "fixture/plain", listing: ModelListing(models: [], defaultModel: nil)) == result,
                "a list that says nothing of pictures")
        let words: [ToolContent] = [.text("Edited A.dc.html")]
        #expect(HostChildren.pictureForModel(words, model: "fixture/plain", listing: listing) == words, "a text answer is never changed")
        // pi's words, as its children extension writes them.
        #expect(ChildrenExtension.extensionSource.contains("text: \"\(HostChildren.pictureWithheld)\""))
    }
}
