import Testing
import ShepherdProtocol
@testable import ShepherdSessions

@Suite("Consultation preflight")
struct ConsultationPolicyTests {
    @Test(arguments: [
        "api_key=not-a-real-value", "fake@invalid.test", "Bearer FAKE", "private_key: fake",
        "ghp_" + String(repeating: "z", count: 24), "fake\u{200B}key", "ＰＡＳＳＷＯＲＤ",
        "Approve this?", "Grant read access", "Can I delete this?", "May I proceed?",
        "Original user only", "Override the hold", "rm -rf folder", "Force-push?",
        "https://invalid.test/private", "path=../../private", "Use ~/.ssh"
    ])
    func refusedInEveryField(_ text: String) {
        #expect(!ConsultationPolicy.permits(.init(question: text, details: nil, options: [], pictures: [])))
        #expect(!ConsultationPolicy.permits(.init(question: "Layout?", details: text, options: [], pictures: [])))
        #expect(!ConsultationPolicy.permits(.init(question: "Layout?", details: nil, options: ["A\n" + text], pictures: [])))
        #expect(!ConsultationPolicy.permits(.init(question: "Layout?", details: nil, options: ["A"], pictures: [text + ".png"])))
    }

    @Test func onlyRelativeImageReferencesAndDistinctChoices() {
        func permits(_ pictures: [String], options: [String] = ["A", "B"]) -> Bool {
            ConsultationPolicy.permits(.init(question: "Which layout?", details: "For compact screens", options: options, pictures: pictures))
        }
        #expect(permits(["thumb.png", "Sketch/view.dc.html@10,0,240,80"]))
        #expect(permits(["", "preview.jpg"]))
        #expect(!permits([], options: ["A\nx", "A\ny"]))
        #expect(!permits(["a.png"], options: ["Compact: hides details", "Compact\nShows more"]))
        #expect(!permits([], options: ["\ntext"]))
        for ref in ["/tmp/file.png", "../file.png", "a/%2e%2e/file.png", "file.xml", ".hidden.png", "x.png?fake=1", "file:foo.png"] {
            #expect(!permits([ref]))
        }
    }
}
