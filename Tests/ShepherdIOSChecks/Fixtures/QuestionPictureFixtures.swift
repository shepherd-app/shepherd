import Foundation
import UIKit
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

// Screens for a question whose options carry pictures (AskPicsPhone, AskPicsPhoneCloser): the cards to swipe (on iPad with
// room, the Mac's row), then one option full screen. The pictures are made-up boards of an imaginary chat app's composer
// ("acme-chat"), served by the fixture host as a host serves them.
enum QuestionPictureFixture {
    static let names = ["Words in the box", "Floating pill", "Talk mode"]
    static let descriptions = ["They appear in the message as you talk",
                               "A pill above the composer shows the words; they land in the message when you let go.",
                               "The composer becomes a voice panel"]

    static func id(_ index: Int) -> String { "q:d-pics|\(index)|" + String(repeating: "\(index + 1)", count: 64) }

    /// A composer as a board draws it, 560 × 220 at 2x: the words being dictated, a floating pill, or a long waveform.
    static func board(_ variant: Int) -> Data {
        let size = CGSize(width: 560, height: 220)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        return UIGraphicsImageRenderer(size: size, format: format).pngData { context in
            UIColor(white: 0.98, alpha: 1).setFill()
            context.fill(CGRect(origin: .zero, size: size))
            let box = UIBezierPath(roundedRect: CGRect(x: 18, y: 112, width: 524, height: 90), cornerRadius: 12)
            UIColor.white.setFill()
            box.fill()
            UIColor(white: 0.9, alpha: 1).setStroke()
            box.stroke()
            let text = variant == 0 ? "Yes, cap it at five attempts and log each retry with the event ID" : "Follow up, or / for commands"
            (text as NSString).draw(at: CGPoint(x: 32, y: 126), withAttributes: [
                .font: UIFont.systemFont(ofSize: 13), .foregroundColor: variant == 0 ? UIColor(white: 0.1, alpha: 1) : UIColor(white: 0.6, alpha: 1)])
            func bars(x: CGFloat, y: CGFloat, count: Int, color: UIColor) {
                color.setFill()
                for index in 0..<count {
                    let height = CGFloat(4 + (index * 7 % 11))
                    UIBezierPath(roundedRect: CGRect(x: x + CGFloat(index) * 4, y: y - height / 2, width: 2, height: height), cornerRadius: 1).fill()
                }
            }
            UIColor(red: 0.85, green: 0.25, blue: 0.2, alpha: 1).setFill()
            if variant != 1 {
                UIBezierPath(ovalIn: CGRect(x: 32, y: 175, width: 6, height: 6)).fill()
                bars(x: 46, y: 178, count: variant == 2 ? 70 : 16, color: UIColor(white: 0.2, alpha: 1))
            } else {
                let pill = UIBezierPath(roundedRect: CGRect(x: 110, y: 60, width: 340, height: 34), cornerRadius: 17)
                UIColor(white: 0.12, alpha: 1).setFill()
                pill.fill()
                UIColor(red: 0.85, green: 0.25, blue: 0.2, alpha: 1).setFill()
                UIBezierPath(ovalIn: CGRect(x: 126, y: 74, width: 6, height: 6)).fill()
                bars(x: 140, y: 77, count: 12, color: .white)
                ("…log each retry with the event ID" as NSString).draw(at: CGPoint(x: 194, y: 69), withAttributes: [
                    .font: UIFont.systemFont(ofSize: 12), .foregroundColor: UIColor.white])
                ("Hold fn to talk" as NSString).draw(at: CGPoint(x: 32, y: 170), withAttributes: [
                    .font: UIFont.systemFont(ofSize: 10), .foregroundColor: UIColor(white: 0.6, alpha: 1)])
            }
            UIColor(white: 0.1, alpha: 1).setFill()
            UIBezierPath(ovalIn: CGRect(x: 510, y: 168, width: 20, height: 20)).fill()
        }
    }

    static let pictures: [String: Data] = Dictionary(uniqueKeysWithValues: (0..<3).map { (id($0), board($0)) })

    /// The question as the host publishes it once its pictures are drawn.
    static func snapshot() -> NativeThreadSnapshot {
        var options: [String] = []
        var drawn: [NativeQuestionPicture] = []
        for index in 0..<3 {
            options.append(names[index] + (index == 0 ? " (Recommended)" : "") + "\n" + descriptions[index])
            drawn.append(NativeQuestionPicture(option: index + 1, design: "acme-chat", board: "Dictation\(index + 1).dc.html", imageID: id(index),
                                               width: 1120, height: 440, byteCount: pictures[id(index)]?.count))
        }
        typealias F = FixtureData
        var snapshot = ThreadFixtures.rpc(F.snapshot([
            F.user("p1", "Draw a few ways dictation could look in the composer."),
            F.assistant("p2", "I drew three ways the composer could show your words while you talk. Pick one below.", at: 9_000),
        ], running: true, dialogs: [
            NativeThreadDialog(id: "d-pics", kind: .input, title: "How should the composer show dictation?", options: options,
                               placeholder: "Say anything", pictures: drawn),
        ]))
        snapshot.supportedActions.append("images")
        return snapshot
    }

    static func hosts(decision: Bool = false) -> [FixtureHostData] {
        var lead = snapshot()
        if decision {
            lead.messages = []
            lead.dialogs[0].title = "W16 · Which dictation look should W16 build?"
            lead.dialogs[0].pendingQuestionCount = 2
            lead.dialogs[0].consultation = .init(address: .init(work: 16, questionID: UUID(), attempt: UUID()),
                                                 leadID: FixtureData.dock, workerID: FixtureData.preview,
                                                 workTitle: "Show dictation in the composer", surface: .leadDecision)
        }
        var hosts = ThreadFixtures.hosts(dock: lead)
        let earlier = hosts[0].reply
        hosts[0].reply = { request in ImageFixture.serve(request) { pictures[$0] } ?? earlier?(request) }
        return hosts
    }
}

extension FixtureCatalog {
    /// AskPicsPhone and AskPicsPhoneCloser (iPad: the row, and the same full screen).
    static var questionPictures: [FixtureScreen] {
        let dock = FixtureData.ref(FixtureData.dock)
        func drawn(_ app: MobileApp) async {
            let store = app.threads.store(for: dock)
            await FixtureCheck.wait("the question", seconds: 20) { !store.dialogs.isEmpty }
            await FixtureCheck.wait("its pictures", seconds: 10) {
                (0..<3).allSatisfy { store.images.cached(QuestionPictureFixture.id($0)) != nil }
            }
            try? await Task.sleep(for: .milliseconds(400))
        }
        return [
            FixtureScreen(name: "orchestrator-question", hosts: QuestionPictureFixture.hosts(decision: true), routes: [.thread(dock)], prepare: { app in
                await drawn(app)
            }),
            FixtureScreen(name: "question-pictures", hosts: QuestionPictureFixture.hosts(), routes: [.thread(dock)], prepare: { app in
                await drawn(app)
            }),
            FixtureScreen(name: "question-pictures-full", hosts: QuestionPictureFixture.hosts(), routes: [.thread(dock)], prepare: { app in
                await drawn(app)
                SidebarAutomationsCheck.enableAccessibility()
                await TriggerFlowCheck.press("Look closer at Floating pill")
                try? await Task.sleep(for: .milliseconds(600))
            }),
        ]
    }
}
