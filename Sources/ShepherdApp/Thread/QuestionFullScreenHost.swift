import AppKit
import SwiftUI
import ShepherdUI
import ShepherdProtocol
import ShepherdRemote

// A question's picture full screen over the window (AskFullMac). The question dock opens it and stays mounted
// under it, holding the pick, the draft and the focus; the window draws it. Nothing here answers the question:
// Esc leaves, Return does nothing, a number looks at that option.

/// The window's one full screen picture; nil while none is.
@MainActor @Observable
final class QuestionFullScreenCenter {
    private(set) var state: QuestionFullScreenState?

    func present(_ state: QuestionFullScreenState) {
        if let shown = self.state { close(shown) }
        self.state = state
    }

    /// Closes `state` if it is the one shown.
    func close(_ state: QuestionFullScreenState) {
        guard self.state === state else { return }
        self.state = nil
        state.closed()
    }
}

extension EnvironmentValues {
    /// Where a question's picture opens full screen; nil where no window draws it, and then no way in is shown.
    @Entry var questionFullScreen: QuestionFullScreenCenter?
}

@MainActor @Observable
final class QuestionFullScreenState {
    /// The question as the dock has it now (its pictures can still be on their way).
    var prompt: NativeQuestionPrompt
    private(set) var looking: Int
    /// The dock's pick as the picture opened.
    let picked: Int?
    var zoom = SHPictureZoom.fit
    /// The sharper drawing of the option looked at, once the host has sent it. No other is kept.
    private(set) var preview: (token: UUID, image: CGImage)?
    @ObservationIgnored let pictures: NativeQuestionPictures
    /// Asks the host for an option's sharper drawing; nil leaves the dock's.
    @ObservationIgnored let fetch: (NativeQuestionOption) async -> CGImage?
    /// Makes an option the dock's pick; nil where picks can't be taken.
    @ObservationIgnored let pick: ((Int) -> Void)?
    /// Told once, when it closes.
    @ObservationIgnored let closed: () -> Void

    init(prompt: NativeQuestionPrompt, pictures: NativeQuestionPictures, looking: Int, picked: Int?,
         fetch: @escaping (NativeQuestionOption) async -> CGImage?, pick: ((Int) -> Void)?, closed: @escaping () -> Void) {
        self.prompt = prompt
        self.pictures = pictures
        self.looking = looking
        self.picked = picked
        self.fetch = fetch
        self.pick = pick
        self.closed = closed
    }

    var option: NativeQuestionOption? { prompt.options.first { $0.number == looking } }

    /// Looks at another option, whole. It is not picked.
    func look(_ number: Int) {
        guard number != looking, prompt.options.contains(where: { $0.number == number }) else { return }
        looking = number
        zoom = .fit
        preview = nil
    }

    /// What is drawn: the sharper drawing, else the dock's at once.
    var image: CGImage? {
        if let preview, preview.token == option?.picture?.previewToken { return preview.image }
        guard let option, case .drawn(let image)? = pictures.picture(option) else { return nil }
        return image
    }

    func loadPreview() async {
        guard let option, let token = option.picture?.previewToken, preview?.token != token,
              let image = await fetch(option), !Task.isCancelled, looking == option.number else { return }
        preview = (token, image)
    }
}

struct QuestionFullScreenOverlay: View {
    var center: QuestionFullScreenCenter
    @State private var keys = QuestionKeyMonitor()

    var body: some View {
        ZStack {
            if let state = center.state {
                SHQuestionPictureFullScreen(
                    question: state.prompt.question, options: QuestionDock.content(state.prompt, pictures: state.pictures).options,
                    looking: state.looking, picked: state.picked, image: state.image,
                    zoom: Binding(get: { state.zoom }, set: { state.zoom = $0 }),
                    look: { state.look($0) },
                    pick: state.pick.map { pick in { pick(state.looking); center.close(state) } },
                    exit: { center.close(state) })
                .task(id: Drawing(option: state.looking, token: state.option?.picture?.previewToken)) { await state.loadPreview() }
                .shTransition(.overlay)
            }
        }
        .background { QuestionKeyReader(monitor: keys) }
        .onChange(of: center.state.map(ObjectIdentifier.init), initial: true) {
            keys.perform = { [center] key, _ in
                guard let state = center.state else { return false }
                switch key {
                case .escape: center.close(state)
                case .number(let number): state.look(number)
                // Return never submits from here.
                case .answer: break
                }
                return true
            }
            keys.watch(center.state != nil)
        }
        .onDisappear { keys.watch(false) }
        .allowsHitTesting(center.state != nil)
        .shAnimation(.overlay, value: center.state != nil)
    }

    private struct Drawing: Equatable {
        var option: Int
        var token: UUID?
    }
}
