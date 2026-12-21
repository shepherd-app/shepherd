import Foundation
import ShepherdProtocol
import Testing
@testable import ShepherdSessions

/// What the host hands a design agent's helpers with a relayed tool's result (`HostChildren+DesignRelay`) is what pi's
/// children extension hands them: pi's words for a picture a helper's model can't view.
@Suite("Design relay words")
struct DesignRelayWordsTests {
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
