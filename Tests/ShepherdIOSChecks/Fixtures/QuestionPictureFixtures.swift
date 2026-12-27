import Foundation
import SwiftUI
import UIKit
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI

// Screens for a question whose options carry pictures (AskPicsPhone, AskPicsPhoneCloser): the cards to swipe (on iPad with
// room, the Mac's row), then one option full screen. The pictures are made-up boards of an imaginary chat app's composer
// ("acme-chat"), served by the fixture host as a host serves them. The full screen screens (AskFullTouch) are the
// isolated fixture a reviewer checks it on: no Mac, no pi.
enum QuestionPictureFixture {
    static let names = ["Words in the box", "Floating pill", "Talk mode"]
    static let descriptions = ["They appear in the message as you talk",
                               "A pill above the composer shows the words; they land in the message when you let go.",
                               "The composer becomes a voice panel"]

    static func id(_ index: Int) -> String { "q:d-pics|\(index)|" + String(repeating: "\(index + 1)", count: 64) }

    /// The fresh id the host gives each drawing's sharper copy.
    static let tokens = (0..<3).map { _ in UUID() }

    /// A Mac window as a board draws it, 1440 × 900: the threads, the last of the chat and the composer with the words
    /// being dictated (in the composer, in a floating pill, or as a long waveform). `scale` sets how many pixels it has.
    static func board(_ variant: Int, scale: CGFloat) -> Data {
        let size = CGSize(width: 1440, height: 900)
        return draw(size, scale: scale) { context in
            fill(CGRect(origin: .zero, size: size), white: 0.975)
            box(CGRect(x: 10, y: 10, width: 260, height: 880), radius: 14, white: 0.93)
            for (index, color) in [UIColor.systemRed, .systemYellow, .systemGreen].enumerated() {
                color.setFill()
                UIBezierPath(ovalIn: CGRect(x: 28 + CGFloat(index) * 22, y: 30, width: 12, height: 12)).fill()
            }
            for (index, row) in ["New thread", "Designs", "Loops", "Issues & PRs", "", "Retry failed webhooks", "Fix the checkout layout",
                                 "Fix pay button jump", "Payments metrics audit"].enumerated() where !row.isEmpty {
                if index == 5 { box(CGRect(x: 20, y: 74 + CGFloat(index) * 44, width: 240, height: 38), radius: 8, white: 0.87) }
                text(row, at: CGPoint(x: 32, y: 84 + CGFloat(index) * 44), size: 15)
            }
            text("Retry failed webhooks", at: CGPoint(x: 310, y: 30), size: 17, weight: .semibold)
            box(CGRect(x: 760, y: 90, width: 520, height: 44), radius: 22, white: 0.91)
            text("Webhook deliveries that fail should retry instead of being dropped.", at: CGPoint(x: 780, y: 102), size: 14)
            for (index, line) in ["Failed deliveries now go back on the queue and retry with exponential backoff, starting at 2 seconds.",
                                  "The tests in webhook_retry_test.go pass.",
                                  "Right now there's no limit on attempts. Want me to cap them, and should each retry be logged?"].enumerated() {
                text(line, at: CGPoint(x: 420, y: 176 + CGFloat(index) * 34), size: 16)
            }
            if variant == 1 {
                box(CGRect(x: 610, y: 690, width: 490, height: 46), radius: 23, white: 0.12)
                UIColor(red: 0.85, green: 0.25, blue: 0.2, alpha: 1).setFill()
                UIBezierPath(ovalIn: CGRect(x: 630, y: 709, width: 8, height: 8)).fill()
                bars(context, x: 650, y: 713, count: 12, color: .white)
                text("…log each retry with the event ID", at: CGPoint(x: 712, y: 704), size: 15, color: .white)
                text("esc cancels", at: CGPoint(x: 1000, y: 705), size: 13, color: UIColor(white: 0.65, alpha: 1))
            }
            box(CGRect(x: 420, y: 756, width: 870, height: 112), radius: 18, white: 1, line: true)
            text(variant == 0 ? "Yes, cap it at five attempts and log each retry with the event ID" : "Follow up, or / for commands",
                 at: CGPoint(x: 442, y: 776), size: 16, color: UIColor(white: variant == 0 ? 0.1 : 0.6, alpha: 1))
            if variant != 1 {
                UIColor(red: 0.85, green: 0.25, blue: 0.2, alpha: 1).setFill()
                UIBezierPath(ovalIn: CGRect(x: 446, y: 832, width: 9, height: 9)).fill()
                bars(context, x: 466, y: 836, count: variant == 2 ? 130 : 30, color: UIColor(white: 0.2, alpha: 1))
            } else {
                text("Hold fn to talk", at: CGPoint(x: 442, y: 828), size: 13, color: UIColor(white: 0.6, alpha: 1))
            }
            UIColor(white: 0.1, alpha: 1).setFill()
            UIBezierPath(ovalIn: CGRect(x: 1240, y: 820, width: 30, height: 30)).fill()
        }
    }

    /// A phone's screen as an image file shows it, 390 × 844: a standalone picture taller than it is wide.
    static func screen(_ variant: Int, scale: CGFloat) -> Data {
        let size = CGSize(width: 390, height: 844)
        return draw(size, scale: scale) { context in
            fill(CGRect(origin: .zero, size: size), white: 0.975)
            text("Retry failed webhooks", at: CGPoint(x: 110, y: 64), size: 16, weight: .semibold)
            box(CGRect(x: 72, y: 120, width: 300, height: 58), radius: 18, white: 0.91)
            text("Webhook deliveries that fail should", at: CGPoint(x: 88, y: 130), size: 14)
            text("retry instead of being dropped.", at: CGPoint(x: 88, y: 150), size: 14)
            for (index, line) in ["Failed deliveries now retry with backoff,", "starting at 2 seconds. The tests pass.", "",
                                  "Want me to cap the attempts?"].enumerated() {
                text(line, at: CGPoint(x: 20, y: 206 + CGFloat(index) * 24), size: 15)
            }
            box(CGRect(x: 62, y: 716, width: 312, height: 96), radius: 20, white: 1, line: true)
            text(variant == 0 ? "Yes, cap it at five attempts" : "Follow up", at: CGPoint(x: 78, y: 732), size: 14)
            bars(context, x: 78, y: 786, count: variant == 2 ? 60 : 24, color: UIColor(white: 0.2, alpha: 1))
            UIColor(white: 0.1, alpha: 1).setFill()
            UIBezierPath(ovalIn: CGRect(x: 338, y: 772, width: 28, height: 28)).fill()
        }
    }

    private static func draw(_ size: CGSize, scale: CGFloat, _ body: @escaping (UIGraphicsImageRendererContext) -> Void) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).pngData(actions: body)
    }

    private static func fill(_ rect: CGRect, white: CGFloat) {
        UIColor(white: white, alpha: 1).setFill()
        UIRectFill(rect)
    }

    private static func box(_ rect: CGRect, radius: CGFloat, white: CGFloat, line: Bool = false) {
        let path = UIBezierPath(roundedRect: rect, cornerRadius: radius)
        UIColor(white: white, alpha: 1).setFill()
        path.fill()
        guard line else { return }
        UIColor(white: 0.88, alpha: 1).setStroke()
        path.stroke()
    }

    private static func text(_ text: String, at point: CGPoint, size: CGFloat, weight: UIFont.Weight = .regular,
                             color: UIColor = UIColor(white: 0.1, alpha: 1)) {
        (text as NSString).draw(at: point, withAttributes: [.font: UIFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color])
    }

    private static func bars(_ context: UIGraphicsImageRendererContext, x: CGFloat, y: CGFloat, count: Int, color: UIColor) {
        color.setFill()
        for index in 0..<count {
            let height = CGFloat(4 + (index * 7 % 13))
            context.fill(CGRect(x: x + CGFloat(index) * 5, y: y - height / 2, width: 2.5, height: height))
        }
    }

    /// The question as the host publishes it once its pictures are drawn, and what it serves for them: each card's
    /// picture (1600 on its longest side) and, for full screen, the sharper copy. `standalone` shows image files of a
    /// phone's screen in place of boards. `decision` docks it as a worker's escalated decision on its lead.
    static func host(standalone: Bool, decision: Bool = false) -> [FixtureHostData] {
        let points: CGFloat = standalone ? 844 : 1440
        let card = (0..<3).map { standalone ? screen($0, scale: 1600 / points) : board($0, scale: 1600 / points) }
        let sharp = (0..<3).map { standalone ? screen($0, scale: 3) : board($0, scale: 2) }
        let pictures = Dictionary(uniqueKeysWithValues: (0..<3).map { (id($0), card[$0]) })
        let previews = Dictionary(uniqueKeysWithValues: (0..<3).map { (tokens[$0], sharp[$0]) })
        var options: [String] = []
        var drawn: [NativeQuestionPicture] = []
        for index in 0..<3 {
            options.append(names[index] + (index == 0 ? " (Recommended)" : "") + "\n" + descriptions[index])
            let size = UIImage(data: card[index])!.cgImage!
            var picture = NativeQuestionPicture(option: index + 1, design: standalone ? nil : "acme-chat",
                                                board: standalone ? nil : "Dictation\(index + 1).dc.html", imageID: id(index),
                                                width: size.width, height: size.height, byteCount: card[index].count)
            picture.previewToken = tokens[index]
            drawn.append(picture)
        }
        typealias F = FixtureData
        var snapshot = ThreadFixtures.rpc(F.snapshot([
            F.user("p1", "Draw a few ways dictation could look in the composer."),
            F.assistant("p2", "I drew three ways the composer could show your words while you talk. Pick one below.", at: 9_000),
        ], running: true, dialogs: [
            NativeThreadDialog(id: "d-pics", kind: .input, title: "How should the composer show dictation?", options: options,
                               placeholder: "Say anything", pictures: drawn),
        ]))
        if decision {
            snapshot.messages = []
            snapshot.dialogs[0].title = "W16 · Which dictation look should W16 build?"
            snapshot.dialogs[0].pendingQuestionCount = 2
            snapshot.dialogs[0].consultation = .init(address: .init(work: 16, questionID: UUID(), attempt: UUID()),
                                                     leadID: FixtureData.dock, workerID: FixtureData.preview,
                                                     workTitle: "Show dictation in the composer", surface: .leadDecision)
        }
        snapshot.supportedActions += ["images", "questionPreview"]
        var hosts = ThreadFixtures.hosts(dock: snapshot)
        let earlier = hosts[0].reply
        hosts[0].reply = { request in
            preview(request, previews) ?? ImageFixture.serve(request) { pictures[$0] } ?? earlier?(request)
        }
        return hosts
    }

    /// One piece of an option's sharper picture, as the host pages it.
    private static func preview(_ request: RemoteRequest, _ previews: [UUID: Data]) -> RemoteReply? {
        guard case .nativeThread(let id, _, .questionPreview(let query)) = request, let data = previews[query.token] else { return nil }
        let end = min(data.count, query.offset + NativeImage.chunkBytes)
        return .nativeThread(id: id, result: .imageChunk(value: NativeImageChunk(
            imageID: query.token.uuidString, mimeType: "image/png", totalBytes: data.count, offset: query.offset,
            data: data.subdata(in: query.offset..<end))))
    }
}

/// The viewer as a caller that passes no drawing uses it (its signature before `image`): it zooms each option's own
/// picture, and another tab shows that one's.
private struct OwnPicturesViewer: View {
    let pictures: [Int: SHQuestionPicture]
    @State private var looking = 2

    var body: some View {
        SHQuestionPictureViewer(question: "How should the composer show dictation?",
                                options: QuestionPictureFixture.names.enumerated().map {
                                    SHQuestionDockOption(number: $0.offset + 1, title: $0.element, hasPicture: true)
                                },
                                pictures: pictures, looking: $looking, pick: { _ in }, close: {})
    }

    /// Presented over the app's window, as a thread's cover is.
    static func present() {
        let pictures: [Int: SHQuestionPicture] = Dictionary(uniqueKeysWithValues: (0..<3).map { index in
            let image = UIImage(data: QuestionPictureFixture.board(index, scale: 1600.0 / 1440))!.cgImage!
            return (index + 1, .picture(Image(decorative: image, scale: 2), size: CGSize(width: image.width, height: image.height)))
        })
        let window = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow)
        let cover = UIHostingController(rootView: OwnPicturesViewer(pictures: pictures))
        cover.modalPresentationStyle = .fullScreen
        window?.rootViewController?.present(cover, animated: false)
    }
}

extension FixtureCatalog {
    /// AskPicsPhone and AskFullTouch: the cards, then one option full screen as it opens (a wide board fills a
    /// narrow screen), fitted, at 100% with the controls hidden, and a standalone tall image.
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
        func screen(_ name: String, standalone: Bool = false, decision: Bool = false, press: [String] = []) -> FixtureScreen {
            FixtureScreen(name: name, hosts: QuestionPictureFixture.host(standalone: standalone, decision: decision), routes: [.thread(dock)], prepare: { app in
                await drawn(app)
                guard !press.isEmpty else { return }
                SidebarAutomationsCheck.enableAccessibility()
                for label in press {
                    await TriggerFlowCheck.press(label)
                    try? await Task.sleep(for: .milliseconds(600))
                }
            })
        }
        let look = "Look closer at Floating pill"
        let own = FixtureScreen(name: "question-pictures-full-own", prepare: { _ in
            OwnPicturesViewer.present()
            try? await Task.sleep(for: .milliseconds(600))
            SidebarAutomationsCheck.enableAccessibility()
            // Only the zoomable picture answers to its name: pressing it hides the controls, and again shows them.
            for label in ["Talk mode", "Fit", "Picture of Talk mode", "Picture of Talk mode"] {
                await TriggerFlowCheck.press(label)
                try? await Task.sleep(for: .milliseconds(600))
            }
        })
        return [
            own,
            screen("orchestrator-question", decision: true),
            screen("question-pictures"),
            screen("question-pictures-full", press: [look]),
            screen("question-pictures-full-fit", press: [look, "Fit"]),
            screen("question-pictures-full-bare", press: [look, "100%", "Picture of Floating pill"]),
            screen("question-pictures-full-image", standalone: true, press: [look]),
        ]
    }
}
