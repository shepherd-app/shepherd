import SwiftUI
import ShepherdUI
import ShepherdProtocol
import ShepherdRemote
import ShepherdViews

/// pi's question in the composer's place (QuestionDockRadio, with the MobileQuestion, iPadQuestion and
/// DuoClosedQuestion geometry), so a blocked agent is always answerable. It follows the question dock's
/// rules (`NativeQuestionPrompt`, as the Mac's dock does):
/// the question with its details folded, radio rows to pick, then Answer, or Skip to answer
/// nothing; a yes or a no that answers on a tap; an open question's field. Hiding (the chevron
/// in its head) folds it without answering.
struct QuestionPanel: View {
    let prompt: NativeQuestionPrompt
    let count: Int
    let enabled: Bool
    /// The thread's images, where the options' pictures (AskPics) are fetched from.
    let images: NativeThreadImages?
    /// The host's sharper drawing of an option's picture, for full screen; nil keeps the card's.
    let preview: (NativeQuestionOption) async -> CGImage?
    let hide: (() -> Void)?
    /// Skip tells the asker the person didn't answer. A coordinator's decision has no such answer (it stays open until answered or
    /// closed), so its panel draws none.
    let skips: Bool
    let answer: (NativeQuestionAnswer) -> Void
    @Environment(\.composerMaxHeight) private var maxHeight
    @Environment(\.composerCovered) private var covered
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(MobileNavigator.self) private var navigator: MobileNavigator?
    /// Where the thread keeps the picks (`ComposerState.questionDrafts`); without it they last as long as the panel.
    private let kept: Binding<NativeQuestionDraft?>?
    @State private var local: NativeQuestionDraft
    @FocusState private var field: SHQuestionDockField?
    @State private var pictures = NativeQuestionPictures()
    /// The option looked at full screen (AskFullTouch).
    @State private var looking: Int?
    /// The sharper drawing of the option looked at, once the host has sent it. No other is kept.
    @State private var sharper: (token: UUID, image: CGImage)?
    /// The panel's width inside its padding, measured: half an open Duo is regular yet too narrow for cards side by side.
    @State private var cardsWidth: CGFloat = 0

    init(prompt: NativeQuestionPrompt, count: Int = 1, enabled: Bool, images: NativeThreadImages? = nil,
         preview: @escaping (NativeQuestionOption) async -> CGImage? = { _ in nil }, hide: (() -> Void)? = nil,
         skips: Bool = true, draft: Binding<NativeQuestionDraft?>? = nil, answer: @escaping (NativeQuestionAnswer) -> Void) {
        self.skips = skips
        self.prompt = prompt
        self.count = prompt.questionCount(visible: count)
        self.enabled = enabled
        self.images = images
        self.preview = preview
        self.hide = hide
        self.answer = answer
        kept = draft
        _local = State(initialValue: NativeQuestionDraft(prompt))
    }

    private var draft: NativeQuestionDraft {
        get { kept?.wrappedValue ?? local }
        nonmutating set {
            if let kept { kept.wrappedValue = newValue } else { local = newValue }
        }
    }
    private var picks: NativeQuestionPicks {
        get { draft.picks }
        nonmutating set { draft.picks = newValue }
    }
    private var preselected: Int? {
        get { draft.preselected }
        nonmutating set { draft.preselected = newValue }
    }

    var body: some View {
        let sh = Color.sh
        // A picture question's sheet has no hide chevron (AskPicsPhone).
        SHQuestionCard(count: count, question: prompt.question, hide: prompt.hasPictures ? nil : hide) {
            if let dock = prompt.leadDecision {
                SHQuestionSource(work: dock.address.work, title: dock.workTitle, workerID: dock.workerID.rawValue)
                    .padding(.horizontal, SHTouchQuestionMetrics.headInset)
                    .padding(.vertical, -SH.Space.m)
            }
            // The details and answers scroll inside a panel too tall for the screen (long
            // details, a large text size); Answer stays in reach under them. A picture question with nothing
            // more to say goes straight from its headline to its cards (AskPicsPhone).
            if pinsYesNo ? prompt.details != nil || prompt.message != nil : !prompt.hasPictures || prompt.details != nil || prompt.message != nil || notice != nil {
            VStack(alignment: .leading, spacing: SH.Space.xs) {
                if let details = prompt.details { SHQuestionDetails(details, maxHeight: nil).padding(.horizontal, SHTouchQuestionMetrics.headInset) }
                if let message = prompt.message {
                    Text(message).font(.sh(.code)).foregroundStyle(sh.textPrimary).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(SH.Space.l)
                        .background(sh.bgSunken, in: RoundedRectangle(cornerRadius: SH.Radius.m))
                        .shBorder(sh.lineSubtle, radius: SH.Radius.m)
                        .padding(.horizontal, SHTouchQuestionMetrics.headInset)
                }
                if !pinsYesNo { answers }
            }
            .fittedScroll(maxHeight: maxHeight * MobileLayout.questionScrollShare)
            }
            if pinsYesNo { VStack(alignment: .leading, spacing: SH.Space.xs) { answers } }
            if prompt.hasPictures {
                pictureCards
                pictureFooter
            } else if prompt.showsAnswer {
                buttons
            }
        }
        .accessibilityLabel("Question: \(prompt.question)")
        .task(id: prompt.options.compactMap(\.picture?.imageID)) { pictures.load(prompt, from: images) }
        .onDisappear { pictures.cancel() }
        .onChange(of: covered && field != nil) { _, hidden in if hidden { field = nil } }
        // A pick the person made is theirs; a question whose pictures all failed drops the one it opened with.
        .onChange(of: picks.picked) { _, picked in if picked != preselected { preselected = nil } }
        .onChange(of: prompt.hasPictures) {
            picks = NativeQuestionPicks.settling(picks, preselected: preselected, prompt: prompt)
            if !prompt.hasPictures { preselected = nil }
        }
        .fullScreenCover(isPresented: Binding(get: { looking != nil }, set: { if !$0 { looking = nil } }),
                         onDismiss: { sharper = nil }) {
            if let shown = looking { fullScreen(shown) }
        }
    }

    /// One option's picture over the thread. The panel stays under it with its pick and words; nothing is
    /// answered from here.
    private func fullScreen(_ shown: Int) -> some View {
        let option = prompt.options.first { $0.number == shown }
        let token = option?.picture?.previewToken
        let drawn: CGImage? = if let sharper, sharper.token == token {
            sharper.image
        } else if let option, case .drawn(let image)? = pictures.picture(option) {
            image
        } else {
            nil
        }
        let picks: ((Int) -> Void)? = enabled && prompt.blocked == nil ? { number in
            pick(number)
            looking = nil
        } : nil
        return SHQuestionPictureViewer(question: prompt.foldedQuestion, options: pictureOptions,
                                       pictures: drawnQuestionPictures(prompt, pictures), image: drawn,
                                       looking: Binding(get: { shown }, set: { looking = $0 }),
                                       closeInBar: navigator?.hingeClosed != nil, pick: picks, close: { looking = nil })
            .task(id: Drawing(option: shown, token: token)) {
                sharper = nil
                guard let option, let token, let image = await preview(option), !Task.isCancelled else { return }
                sharper = (token, image)
            }
    }

    private struct Drawing: Equatable {
        var option: Int
        var token: UUID?
    }

    /// The options as the picture cards draw them; one whose picture couldn't be had shows without it.
    private var pictureOptions: [SHQuestionDockOption] {
        prompt.options.map { option in
            SHQuestionDockOption(number: option.number, title: option.title, detail: option.detail, recommended: option.recommended,
                                 hasPicture: pictures.picture(option) != nil, opensBoard: false)
        }
    }

    /// A yes and a no answer on a tap, so they stay under the scrolling part as Answer does; stacked at accessibility sizes
    /// they are too tall for that and scroll with the rest.
    private var pinsYesNo: Bool { prompt.kind == .yesNo && !typeSize.isAccessibilitySize }

    /// The answers, then why they can't be taken.
    @ViewBuilder private var answers: some View {
        choices.disabled(!enabled || prompt.blocked != nil)
        if let notice {
            Text(notice).font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary).padding(.horizontal, SHTouchQuestionMetrics.headInset)
        }
    }

    /// Picking another option moves the pick (and empties the field); nothing is answered until Answer.
    private func pick(_ number: Int) {
        guard enabled, prompt.blocked == nil else { return }
        guard prompt.multiple == nil else { return picks = prompt.toggled(number, in: picks) }
        var next = picks
        next.picked = number
        picks = NativeQuestionPicks.exclusive(picks, next)
    }

    /// AskPicsPhone: cards to swipe, running to the sheet's edge where the next one is cut; on iPad with room, the Mac's row.
    @ViewBuilder private var pictureCards: some View {
        let M = SHTouchQuestionMetrics.self
        let wide = sizeClass == .regular
            && (cardsWidth == 0 || SHQuestionPictureMetrics.rowFits(prompt.options.count, width: cardsWidth - M.headInset * 2))
        ZStack {
            if wide {
                SHQuestionPictureCarousel(options: pictureOptions, pictures: drawnQuestionPictures(prompt, pictures), picked: picks.picked, wide: true,
                                          pick: pick, look: { looking = $0 })
                    .padding(.horizontal, M.headInset)
            } else {
                SHQuestionPictureCarousel(options: pictureOptions, pictures: drawnQuestionPictures(prompt, pictures), picked: picks.picked, wide: false,
                                          margin: M.cardPadding.leading + M.headInset, pick: pick, look: { looking = $0 })
                    .padding(.horizontal, -M.cardPadding.leading)
            }
        }
        .frame(maxWidth: .infinity)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { cardsWidth = $0 }
        .disabled(!enabled || prompt.blocked != nil)
    }

    /// AskPicsPhone's foot: "Something else…" beside Answer.
    private var pictureFooter: some View {
        let ready = enabled && prompt.answer(picks) != nil
        return HStack(spacing: SH.Space.m) {
            if prompt.allowsText {
                TextField(SHQuestionTextRow.placeholder, text: Binding(get: { picks.text }, set: { text in
                    var next = picks
                    next.text = text
                    picks = NativeQuestionPicks.exclusive(picks, next)
                }))
                .textFieldStyle(.plain)
                .font(.sh(.body))
                .foregroundStyle(Color.sh.textPrimary)
                .padding(.horizontal, SH.Space.l)
                .frame(minHeight: SH.Height.touch)
                // The board's field: a capsule on the card.
                .background(Color.sh.bgRaised, in: Capsule())
                .shBorder(Color.sh.lineStrong, in: Capsule())
                .focused($field, equals: .text)
                .disabled(!enabled || prompt.blocked != nil)
                .accessibilityLabel("Something else")
            } else {
                Spacer(minLength: 0)
            }
            if skips && prompt.consultation != nil { skipButton }
            Button("Answer") { send() }.buttonStyle(.shTouchPill(.primary)).disabled(!ready)
        }
        .padding(.top, SHTouchQuestionMetrics.footerTop)
        .padding(.horizontal, SHTouchQuestionMetrics.headInset)
    }

    /// How many can be picked, said in the fixed foot so a list too long for the panel can't hide it.
    private var footHint: String? {
        !prompt.hasPictures && prompt.notice == prompt.selectionHint ? prompt.selectionHint : nil
    }

    /// The line under the answers; the hint is the foot's.
    private var notice: String? { footHint == nil ? prompt.notice : nil }

    /// The asker's answers: radio rows, a yes and a no, or the field.
    @ViewBuilder private var choices: some View {
        switch prompt.kind {
        case .choice where prompt.hasPictures:
            // Drawn outside the scrolling part (`pictureCards`), so they can run to the sheet's edge.
            EmptyView()
        case .choice:
            VStack(spacing: SH.Space.xxs) {
                ForEach(prompt.options) { option in
                    SHQuestionRadioRow(SHQuestionDockOption(number: option.number, title: option.title, detail: option.detail,
                                                            recommended: option.recommended),
                                       picked: prompt.multiple == nil ? picks.picked == option.number : picks.several.contains(option.number),
                                       showsNumber: false) { pick(option.number) }
                }
                if prompt.allowsText {
                    SHQuestionTextRow(text: Binding(get: { picks.text }, set: { text in
                        var next = picks
                        next.text = text
                        picks = NativeQuestionPicks.exclusive(picks, next)
                    }), focus: $field, number: nil)
                }
            }
        case .yesNo:
            VStack(spacing: SH.Space.s) {
                // Side by side, each answering on a tap; stacked at accessibility sizes.
                let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: SH.Space.s))
                    : AnyLayout(HStackLayout(alignment: .top, spacing: SH.Space.s))
                layout {
                    ForEach(prompt.options) { option in
                        SHQuestionOptionCard(number: option.number, title: option.title, detail: option.detail,
                                             recommended: option.recommended, selected: picks.picked == option.number) {
                            picks.picked = option.number
                            send()
                        }
                        .frame(minHeight: SHTouchQuestionMetrics.yesNoHeight)
                    }
                }
            }
            .padding(.horizontal, SHTouchQuestionMetrics.headInset)
        case .open:
            answerField.padding(.horizontal, SHTouchQuestionMetrics.headInset)
        }
    }

    /// An open question's field.
    private var answerField: some View {
        TextField(prompt.placeholder, text: Binding(get: { picks.text }, set: { picks.text = $0 }), axis: .vertical)
            .textFieldStyle(SHTextFieldStyle(mono: prompt.multiline))
            .lineLimit(prompt.multiline ? 4...12 : 1...6)
            .textInputAutocapitalization(prompt.multiline ? .never : .sentences)
            .autocorrectionDisabled(prompt.multiline)
            .focused($field, equals: .text)
            .accessibilityLabel(prompt.multiline ? "Editor answer" : "Answer")
    }

    /// Skip and Answer (the ink pill, lit once there is an answer), trailing under the rows. The several-picks hint leads them,
    /// or takes its own line where the type is too large for one row.
    @ViewBuilder private var buttons: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: SHTouchQuestionMetrics.footerSpacing) {
                hintLine
                actions
            }
            VStack(alignment: .leading, spacing: SH.Space.xs) {
                hintLine.fixedSize(horizontal: false, vertical: true)
                HStack(spacing: SHTouchQuestionMetrics.footerSpacing) { actions }
            }
        }
        .padding(.top, SHTouchQuestionMetrics.footerTop)
        .padding(.horizontal, SHTouchQuestionMetrics.headInset)
    }

    @ViewBuilder private var hintLine: some View {
        if let footHint { Text(footHint).font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary) }
    }

    @ViewBuilder private var actions: some View {
        let ready = enabled && prompt.answer(picks) != nil
        Spacer(minLength: 0)
        if skips { skipButton }
        Button("Answer") { send() }.buttonStyle(.shTouchPill(.primary)).disabled(!ready).frame(minHeight: SH.Height.touch)
    }

    private func send() {
        guard enabled, let answer = prompt.answer(picks) else { return }
        field = nil
        self.answer(answer)
    }

    private var skipButton: some View {
        Button("Skip") { skip() }
            .buttonStyle(.plain)
            .font(.sh(.ui))
            .foregroundStyle(Color.sh.textSecondary)
            .shTouchTarget(height: SHTouchControlMetrics.pillHeight)
            .disabled(!enabled || prompt.blocked != nil)
            .accessibilityHint("The agent is told you didn't answer")
    }

    private func skip() {
        guard enabled, prompt.blocked == nil else { return }
        field = nil
        answer(.skip)
    }
}
