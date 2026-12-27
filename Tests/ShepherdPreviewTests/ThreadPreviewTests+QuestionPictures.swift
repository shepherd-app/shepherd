import AppKit
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdTestSupport
import ShepherdUI
import SwiftUI
import Testing
@testable import ShepherdApp

/// AskPics and AskPicsCloser on the Mac, light and dark: a question whose options carry pictures, as the host
/// publishes it (`NativeThreadDialog.pictures`), drawn by the dock from its real presentation.
///
///     SHEPHERD_PREVIEW_DIR=/tmp/previews SHEPHERD_PREVIEW_ONLY=questionPictures scripts/check.py ShepherdPreviewTests ThreadPreviewTests
extension ThreadPreviewTests {
    func orchestratorQuestion() async throws {
        let (sample, pictures) = QuestionPictureFixtures.prompt()
        var prompt = sample
        let worker = AgentID()
        let title = "Show dictation in the composer"
        prompt.consultation = .init(address: .init(work: 16, questionID: UUID(), attempt: UUID()),
                                    leadID: .init(), workerID: worker, workTitle: title, surface: .leadDecision)
        let links = SHThreadLinks([.init(id: worker.rawValue, title: title, state: .attention, location: "This Mac")])
        let decision = prompt
        try await Preview.render("orchestrator-question", size: CGSize(width: 782, height: 500)) {
            QuestionDock(prompt: decision, count: 2, enabled: true, hidden: false, focused: false,
                         pictures: pictures, answer: { _ in }, setHidden: { _ in })
                .environment(\.shThreadLinks, links)
                .frame(width: 718)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .padding(.top, 20)
                .background(Color.sh.bgWindow)
        }
    }

    func questionPicturesPicking() async throws {
        let (prompt, pictures) = QuestionPictureFixtures.prompt()
        try await Preview.render("question-pictures", size: CGSize(width: 1184, height: 420)) {
            // As it opens: the recommended option picked.
            QuestionDock(prompt: prompt, enabled: true, hidden: false, focused: false,
                         pictures: pictures, answer: { _ in }, setHidden: { _ in })
                .frame(width: 718)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.leading, 59).padding(.top, 20)
                .background(Color.sh.bgWindow)
        }
    }

    /// One option closer: tabs, Open whole board and Back, the large picture, its description.
    func questionPicturesCloser() async throws {
        let (prompt, pictures) = QuestionPictureFixtures.prompt()
        try await Preview.render("question-pictures-closer", size: CGSize(width: 1184, height: 720)) {
            QuestionDock(prompt: prompt, enabled: true, hidden: false, focused: false, picks: NativeQuestionPicks(picked: 2), looking: 2,
                         pictures: pictures, answer: { _ in }, setHidden: { _ in })
                // Open whole board opens through the thread's references, as a board card's Open in design does.
                .environment(\.designReferences, DesignReferenceChips(agentID: AgentID(rawValue: "a"), io: .init()))
                // And the picture, or Full screen, opens it over the window.
                .environment(\.questionFullScreen, QuestionFullScreenCenter())
                .frame(width: 718)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.leading, 59).padding(.top, 20)
                .background(Color.sh.bgWindow)
        }
    }

    /// A picture taller than the closer's box is fitted in it (narrower, no bands); the cards still fill theirs.
    func questionPicturesCloserTall() async throws {
        let (prompt, pictures) = QuestionPictureFixtures.prompt(size: CGSize(width: 300, height: 480))
        try await Preview.render("question-pictures-closer-tall", size: CGSize(width: 1184, height: 720)) {
            QuestionDock(prompt: prompt, enabled: true, hidden: false, focused: false, picks: NativeQuestionPicks(picked: 1), looking: 1,
                         pictures: pictures, answer: { _ in }, setHidden: { _ in })
                .frame(width: 718)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.leading, 59).padding(.top, 20)
                .background(Color.sh.bgWindow)
        }
    }

    /// AskFullMac: one option's picture over the window. Fit for another option than the picked one (Pick this),
    /// 100%, a crop enlarged by Fit, a standalone portrait image, and a narrow window.
    func questionPicturesFullScreen() async throws {
        let (prompt, pictures) = QuestionPictureFixtures.prompt(size: CGSize(width: 1440, height: 900))
        let options = QuestionDock.content(prompt, pictures: pictures).options
        let board = { (number: Int) in QuestionPictureFixtures.window(number - 1) }
        func screen(_ name: String, width: CGFloat = 1150, looking: Int, picked: Int, image: CGImage,
                    zoom: SHPictureZoom = .fit) async throws {
            try await Preview.render(name, size: CGSize(width: width, height: 665)) {
                SHQuestionPictureFullScreen(question: prompt.question, options: options, looking: looking, picked: picked,
                                            image: image, zoom: .constant(zoom), look: { _ in }, pick: { }, exit: {})
            }
        }
        try await screen("question-full-fit", looking: 2, picked: 1, image: board(2))
        try await screen("question-full-actual", looking: 1, picked: 1, image: board(1), zoom: .actual)
        try await screen("question-full-crop", looking: 1, picked: 1, image: QuestionPictureFixtures.board(0, size: CGSize(width: 620, height: 260)))
        try await screen("question-full-image", looking: 3, picked: 1, image: QuestionPictureFixtures.phone(2))
        try await screen("question-full-narrow", width: 720, looking: 2, picked: 1, image: board(2))
    }

    /// Edge states: pictures still being drawn and one that couldn't be (the recommended one picked as it opens), and five
    /// options that scroll.
    func questionPicturesStates() async throws {
        let (drawing, drawingPictures) = QuestionPictureFixtures.prompt(drawn: [1], failed: [3])
        let (many, manyPictures) = QuestionPictureFixtures.prompt(count: 5)
        try await Preview.render("question-pictures-states", size: CGSize(width: 1184, height: 820)) {
            VStack(alignment: .leading, spacing: 28) {
                QuestionDock(prompt: drawing, enabled: true, hidden: false, focused: false, pictures: drawingPictures,
                             answer: { _ in }, setHidden: { _ in })
                QuestionDock(prompt: many, count: 2, enabled: true, hidden: false, focused: false, picks: NativeQuestionPicks(picked: 4),
                             pictures: manyPictures, answer: { _ in }, setHidden: { _ in })
            }
            .frame(width: 718)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(.leading, 59).padding(.top, 20)
            .background(Color.sh.bgWindow)
        }
    }
}

/// Made-up boards for an imaginary chat app ("acme-chat"): three ways a composer could show dictation, drawn the
/// way a board would be, then cut to the composer as the agent asks.
@MainActor
enum QuestionPictureFixtures {
    static let names = ["Words in the box", "Floating pill", "Talk mode", "Side panel", "Pop-up sheet"]
    static let descriptions = [
        "They appear in the message as you talk", "They wait in a pill until you let go", "The composer becomes a voice panel",
        "A panel beside the thread holds the words", "A sheet rises over the composer while you talk",
    ]
    static let caption = "A pill above the composer shows the words; they land in the message when you let go."

    /// The dialog as the host publishes it once its pictures are drawn (`drawn`, by option; `failed` were dropped), and the
    /// pictures the dock holds.
    /// The crop the live test used: 1500 × 420, about 3.6 : 1, at a board's 560pt width.
    static let wide = CGSize(width: 560, height: 157)

    static func prompt(count: Int = 3, drawn: Set<Int>? = nil, failed: Set<Int> = [],
                       size: CGSize = wide) -> (NativeQuestionPrompt, NativeQuestionPictures) {
        let held = NativeQuestionPictures()
        var options: [String] = []
        var pictures: [NativeQuestionPicture] = []
        for index in 0..<count {
            let number = index + 1
            let name = names[index] + (number == 1 ? " (Recommended)" : "")
            // Written as an agent writes it after "Name: ", lowercase; the dock capitalizes it.
            let description = number == 2 ? caption : descriptions[index]
            options.append(name + "\n" + description.prefix(1).lowercased() + description.dropFirst())
            guard !failed.contains(number) else { continue }
            var picture = NativeQuestionPicture(option: number, design: "acme-chat", board: "Dictation\(number).dc.html")
            if drawn?.contains(number) ?? true {
                let image = board(index % 3, size: size)
                picture.imageID = "q:pics|\(index)|" + String(repeating: "\(number)", count: 64)
                picture.width = image.width
                picture.height = image.height
                held.hold(picture.imageID!, image)
            }
            pictures.append(picture)
        }
        let dialog = NativeThreadDialog(id: "pics", kind: .input, title: "How should the composer show dictation?", options: options,
                                        placeholder: "Say anything", pictures: pictures)
        return (NativeQuestionPrompt(dialog: dialog), held)
    }

    static func board(_ variant: Int, size: CGSize = wide) -> CGImage {
        draw(ComposerBoard(variant: variant, size: size))
    }

    /// A whole Mac window as a board draws it, 1440 × 900: what full screen is for.
    static func window(_ variant: Int) -> CGImage { draw(WindowBoard(variant: variant)) }

    /// A phone's screen as an image file shows it: a standalone picture taller than it is wide.
    static func phone(_ variant: Int) -> CGImage { draw(PhoneBoard(variant: variant)) }

    private static func draw(_ view: some View) -> CGImage {
        let renderer = ImageRenderer(content: view.environment(\.colorScheme, .light))
        renderer.scale = 2
        return renderer.cgImage!
    }
}

/// The imaginary app's window: the threads, the last of the chat and the composer.
private struct WindowBoard: View {
    let variant: Int

    var body: some View {
        let sh = Color.sh
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 18) {
                ForEach(["New thread", "Designs", "Loops", "Issues & PRs"], id: \.self) { Text($0) }
                Text("Working").foregroundStyle(sh.textTertiary).padding(.top, 20)
                Text("Retry failed webhooks").fontWeight(.semibold)
                Text("Fix the checkout layout")
                Text("Payments metrics audit")
                Spacer(minLength: 0)
            }
            .padding(20)
            .frame(width: 260, alignment: .leading)
            .background(sh.bgSunken, in: RoundedRectangle(cornerRadius: 14))
            .padding(10)
            VStack(alignment: .leading, spacing: 16) {
                Text("Retry failed webhooks").fontWeight(.semibold)
                Text("Webhook deliveries that fail should retry instead of being dropped.")
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(sh.bgSunken, in: Capsule())
                    .frame(maxWidth: .infinity, alignment: .trailing)
                Text("Failed deliveries now go back on the queue and retry with exponential backoff, starting at 2 seconds.")
                Text("The tests in webhook_retry_test.go pass.")
                Text("Right now there's no limit on attempts. Want me to cap them, and should each retry be logged?")
                Spacer(minLength: 0)
                ComposerBoard(variant: variant, size: CGSize(width: 900, height: 180))
                    .frame(maxWidth: .infinity)
            }
            .padding(30)
        }
        .font(.sh(.ui))
        .foregroundStyle(sh.textPrimary)
        .frame(width: 1440, height: 900)
        .background(sh.bgWindow)
    }
}

private struct PhoneBoard: View {
    let variant: Int

    var body: some View {
        let sh = Color.sh
        VStack(alignment: .leading, spacing: 16) {
            Text("Retry failed webhooks").fontWeight(.semibold).frame(maxWidth: .infinity).padding(.top, 40)
            Text("Webhook deliveries that fail should retry instead of being dropped.")
                .padding(14)
                .background(sh.bgSunken, in: RoundedRectangle(cornerRadius: 18))
                .padding(.leading, 50)
            Text("Failed deliveries now retry with backoff, starting at 2 seconds. The tests pass.")
            Text("Want me to cap the attempts?")
            Spacer(minLength: 0)
            ComposerBoard(variant: variant, size: CGSize(width: 390, height: 190))
                .padding(.horizontal, -18)
        }
        .font(.sh(.ui))
        .foregroundStyle(sh.textPrimary)
        .padding(18)
        .frame(width: 390, height: 844)
        .background(sh.bgWindow)
    }
}

/// A composer as a board would draw it: the thread's last line, the words being dictated, the composer's row.
private struct ComposerBoard: View {
    let variant: Int
    let size: CGSize

    var body: some View {
        let sh = Color.sh
        VStack(spacing: 14) {
            Spacer(minLength: 0)
            if variant == 1 {
                HStack(spacing: 8) {
                    Circle().fill(sh.failed).frame(width: 6, height: 6)
                    Bars(count: 12)
                    Text("…log each retry with the event ID").font(.sh(.caption))
                    Text("Release to insert · esc cancels").font(.sh(.micro)).opacity(0.6)
                }
                .foregroundStyle(sh.bgWindow)
                .padding(.horizontal, 14).frame(height: 34)
                .background(sh.textPrimary, in: Capsule())
            }
            VStack(alignment: .leading, spacing: 12) {
                Text(variant == 0 ? "Yes, cap it at five attempts and log each retry with the event ID" : "Follow up, or / for commands")
                    .font(.sh(.ui)).foregroundStyle(variant == 0 ? sh.textPrimary : sh.textTertiary)
                HStack(spacing: 8) {
                    Text("+").foregroundStyle(sh.textSecondary)
                    if variant != 1 {
                        Circle().fill(sh.failed).frame(width: 6, height: 6)
                        Bars(count: variant == 2 ? 40 : 14)
                        Text("0:07").font(.sh(.micro)).foregroundStyle(sh.textTertiary)
                    } else {
                        Text("Hold fn to talk").font(.sh(.micro)).foregroundStyle(sh.textTertiary)
                    }
                    Spacer(minLength: 0)
                    Text("claude-opus Medium").font(.sh(.micro)).foregroundStyle(sh.textSecondary)
                    Circle().fill(sh.textPrimary).frame(width: 20, height: 20)
                }
            }
            .padding(14)
            .background(sh.bgRaised, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(sh.lineSubtle))
        }
        .padding(18)
        .frame(width: size.width, height: size.height, alignment: .bottom)
        .background(sh.bgWindow)
    }
}

private struct Bars: View {
    let count: Int

    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<count, id: \.self) { index in
                Capsule().frame(width: 2, height: CGFloat(4 + (index * 7 % 11)))
            }
        }
    }
}
