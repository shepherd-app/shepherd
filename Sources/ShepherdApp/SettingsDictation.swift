import SwiftUI
import ShepherdUI
import ShepherdSpeech

/// Settings ▸ Experiments ▸ Dictation (DictationSettings, DictationSettingsNeeded, DictationSettingsDownloading): the
/// switch, the hold-to-talk key, what happens when you stop; the speech model (Parakeet, downloaded here and only here,
/// or Apple Speech) and its language; and the words to know. Pressing the key or the mic before Parakeet is on this
/// Mac opens this page, which says so and offers it.
struct DictationSettingsPage: View {
    var preferences: DictationPreferences = .shared
    var parakeet: ParakeetDownload = .shared
    var keys: KeybindingsStore = .shared
    /// Apple Speech's own model for the chosen language, read when the page opens.
    var apple: AppleSpeechModel = .shared
    @State private var languages: [SpeechLanguage] = []
    @State private var editingWords = false

    private var settings: DictationSettings { preferences.settings }

    var body: some View {
        @Bindable var preferences = preferences
        SettingsPage(title: "Dictation") {
            SettingsGroup(title: "") {
                SettingsRow(title: "Dictation", subtitle: "Talk into the composer on this Mac, iPhone and iPad. Only inside Shepherd") {
                    SettingsSwitch(label: "Dictation", isOn: $preferences.settings.enabled)
                }
                SettingsRow(title: "Shortcut",
                            subtitle: "Hold to talk, let go to stop. Double-press to keep listening. Works while Shepherd is in front") {
                    shortcut
                }
                SettingsRow(title: "When you stop", subtitle: "What happens to the words") {
                    SHPopupMenu(settings.whenStopped.title, minWidth: 0) {
                        ForEach(DictationStopAction.allCases, id: \.self) { action in
                            Button(action.title) { preferences.settings.whenStopped = action }
                        }
                    }
                    .accessibilityLabel("When you stop: \(settings.whenStopped.title)")
                }
            }
            VStack(alignment: .leading, spacing: SH.Space.m) {
                SHSectionHeader("Speech model", style: .settings).padding(.horizontal, SH.Space.xs)
                    .frame(minHeight: AppLayout.settingsGroupHeaderHeight)
                if let callout { DictationCallout(text: callout).shTransition(.content) }
                SHGroupCard(radius: SHCardRowMetrics.settingsCardRadius, lift: true, rule: Color.sh.lineStrong) {
                    parakeetRow
                    appleRow
                    languageRow
                }
            }
            SettingsGroup(title: "Words to know", footnote: footnote) {
                vocabularyRow
                SettingsRow(title: "Names from the thread", subtitle: "Also listen for file, branch and symbol names the thread has touched") {
                    SettingsSwitch(label: "Names from the thread", isOn: $preferences.settings.threadNames)
                }
            }
        }
        .shAnimation(.content, value: parakeet.state)
        .task(id: settings.engine.rawValue + (settings.language ?? "")) {
            parakeet.refresh()
            let engine = DictationEngines.engine(for: settings.engine)
            languages = await engine.languages()
            await apple.refresh(settings.language)
        }
        .sheet(isPresented: $editingWords) {
            DictationWordsSheet(words: settings.vocabulary) { words in
                DictationController.shared.saveVocabulary(words)
                editingWords = false
            } cancel: { editingWords = false }
        }
    }

    // MARK: Rows

    /// The hold-to-talk key as a keycap; its menu picks another right-hand key. Settings ▸ Keyboard has it too.
    private var shortcut: some View {
        let chord = keys.chord(for: .dictate)
        return Menu {
            ForEach(DictationHoldKey.allCases, id: \.self) { key in
                Button(key.display) { keys.assign(KeyChord(holdKey: key), to: .dictate) }
            }
        } label: {
            SHKeycap(keys: [chord.display])
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .shControlScale(.standard)
        .accessibilityLabel("Shortcut: hold \(chord.display)")
        .help("Choose the key you hold to talk")
    }

    /// The note over the models while Parakeet is chosen and not on this Mac, or downloading.
    private var callout: String? {
        if settings.engine == .apple {
            switch apple.state {
            case .downloadable?:
                return "Dictation needs Apple's speech model for this language on this Mac before it can listen. Download it here, or pick Parakeet."
            case .downloading?: return "Downloading Apple's speech model. Dictation works as soon as it finishes; you can close Settings."
            case .unsupported?: return "Apple Speech doesn't transcribe this language. Pick another language, or Parakeet."
            default: return nil
            }
        }
        switch parakeet.state {
        case .notDownloaded, .failed:
            return "Dictation needs Parakeet on this Mac before it can listen. Download it here, or pick Apple Speech to start now."
        case .downloading:
            return "Downloading Parakeet. Dictation works as soon as it finishes; you can close Settings."
        case .installed:
            return nil
        }
    }

    private var parakeetRow: some View {
        DictationEngineRow(title: DictationEngineChoice.parakeet.title,
                           subtitle: "Fastest and most accurate here. 25 European languages, and it hears which one you speak",
                           chosen: settings.engine == .parakeet, choose: { preferences.settings.engine = .parakeet }) {
            if case .downloading(let done, let total, let left) = parakeet.state {
                HStack(spacing: SH.Space.l) {
                    ProgressView(value: Double(done), total: Double(total))
                        .progressViewStyle(.shBar(tint: Color.sh.textPrimary))
                        .frame(width: AppLayout.dictationProgressWidth)
                    Text([DictationText.progress(done, of: total), DictationText.timeLeft(left)].compactMap { $0 }.joined(separator: ", "))
                        .font(.sh(.caption)).foregroundStyle(Color.sh.textSecondary).monospacedDigit()
                }
                .padding(.top, SH.Space.xs)
            } else if case .failed(let reason) = parakeet.state {
                Text(reason).font(.sh(.caption)).foregroundStyle(Color.sh.failed).fixedSize(horizontal: false, vertical: true)
            }
        } trailing: {
            switch parakeet.state {
            case .installed(let bytes):
                Label("On this Mac, \(DictationText.size(bytes))", systemImage: "checkmark")
                    .font(.sh(.caption)).foregroundStyle(Color.sh.done)
            case .downloading:
                Button("Cancel") { parakeet.cancel() }.buttonStyle(.sh(.secondary, size: .s))
                    .accessibilityLabel("Cancel the Parakeet download")
            case .notDownloaded, .failed:
                Button("Download, \(DictationText.size(ParakeetModel.downloadBytes))") { parakeet.download() }
                    .buttonStyle(.sh(.primary, size: .s))
                    .accessibilityLabel("Download Parakeet, \(DictationText.size(ParakeetModel.downloadBytes))")
            }
        }
    }

    private var appleRow: some View {
        let state = apple.state
        return DictationEngineRow(title: DictationEngineChoice.apple.title,
                                  subtitle: state == .downloadable || state == .downloading
                                      ? "Built in. Apple's model for this language downloads first. Weaker on code names"
                                      : "Built in, nothing to download. Weaker on code names",
                                  chosen: settings.engine == .apple, choose: { preferences.settings.engine = .apple }) {
            if let problem = apple.problem {
                Text(problem).font(.sh(.caption)).foregroundStyle(Color.sh.failed).fixedSize(horizontal: false, vertical: true)
            }
        } trailing: {
            switch state {
            case .downloadable?:
                Button("Download") { Task { await apple.download(settings.language) } }
                    .buttonStyle(.sh(.secondary, size: .s))
                    .accessibilityLabel("Download Apple's speech model")
            case .unsupported?: SettingsValue(text: "Not for this language")
            case .downloading?: SHBusyLabel("Getting it from Apple…")
            case .installed?: SettingsValue(text: "Ready")
            case nil: EmptyView()
            }
        }
    }

    private var languageRow: some View {
        let chosen = settings.language.map { SpeechLanguage(Locale(identifier: $0)).name } ?? "Automatic"
        return SettingsRow(title: "Language",
                           subtitle: settings.engine == .parakeet ? "Parakeet hears it by itself" : "Apple Speech listens in this Mac's language") {
            SHPopupMenu(chosen, minWidth: 0) {
                Button("Automatic") { preferences.settings.language = nil }
                ForEach(languages) { language in
                    Button(language.name) { preferences.settings.language = language.identifier }
                }
            }
            .accessibilityLabel("Language: \(chosen)")
        }
    }

    private var vocabularyRow: some View {
        let words = settings.vocabulary
        return HStack(alignment: .center, spacing: SHCardRowMetrics.settingsControlGap) {
            VStack(alignment: .leading, spacing: SH.Space.s) {
                Text("Vocabulary").font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textPrimary)
                if words.isEmpty {
                    Text("Names and terms to spell right, like the ones in your code").font(.sh(.caption)).foregroundStyle(Color.sh.textSecondary)
                } else {
                    DictationWordChips(words: words)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button("Edit…") { editingWords = true }.buttonStyle(.sh(.secondary, size: .s))
                .accessibilityLabel("Edit the vocabulary")
        }
        .modifier(SHCardRowFrame(settings: true))
        .accessibilityElement(children: .contain)
    }

    private var footnote: String {
        "Speech is turned into text on this Mac and never leaves it. Screen capture uses the same model. "
            + "The vocabulary is shared with the iPhones and iPads connected to this Mac. Parakeet listens for words of three letters or more."
    }
}

/// A gray note over a group (DictationSettingsNeeded): what the page needs from you, in plain words.
private struct DictationCallout: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.sh(.ui, weight: .regular))
            .foregroundStyle(Color.sh.textPrimary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, SH.Space.m + SH.Space.xxs)
            .padding(.horizontal, SH.Space.l)
            .background(Color.sh.bgSunken, in: RoundedRectangle(cornerRadius: SHCardRowMetrics.settingsCardRadius))
    }
}

/// A speech model to choose: its radio, name and what it is, what is under it (progress), and its state or action.
private struct DictationEngineRow<Below: View, Trailing: View>: View {
    let title: String
    let subtitle: String
    let chosen: Bool
    let choose: () -> Void
    @ViewBuilder var below: Below
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .center, spacing: SH.Space.l) {
            Button(action: choose) {
                HStack(alignment: .center, spacing: SH.Space.l) {
                    SHRadioCircle(on: chosen)
                    VStack(alignment: .leading, spacing: SH.Space.xxs) {
                        Text(title).font(.sh(.ui)).foregroundStyle(Color.sh.textPrimary)
                        Text(subtitle).font(.sh(.caption)).foregroundStyle(Color.sh.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                        below
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .accessibilityValue(subtitle)
            .accessibilityAddTraits(chosen ? .isSelected : [])
            trailing.fixedSize()
        }
        .modifier(SHCardRowFrame(settings: true))
    }
}

/// The vocabulary's first words as mono chips, then "+N" for the rest.
private struct DictationWordChips: View {
    let words: [String]
    static let shown = 5

    var body: some View {
        HStack(spacing: SH.Space.s) {
            ForEach(Array(words.prefix(Self.shown).enumerated()), id: \.offset) { _, word in chip(word) }
            if words.count > Self.shown { chip("+\(words.count - Self.shown)") }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(DictationSettings.vocabularySummary(words) ?? "")
    }

    private func chip(_ text: String) -> some View {
        Text(text)
            .font(.sh(.mono))
            .foregroundStyle(Color.sh.textSecondary)
            .lineLimit(1)
            .padding(.horizontal, SH.Space.m)
            .frame(height: SH.Height.controlS)
            .background(Color.sh.bgSunken, in: RoundedRectangle(cornerRadius: SH.Radius.s))
    }
}

/// Edit…: the words, each with its remove button, and a field that adds one on ↩. Save keeps them; ⎋ leaves them.
struct DictationWordsSheet: View {
    @State var words: [String]
    let save: ([String]) -> Void
    let cancel: () -> Void
    @State private var adding = ""
    @FocusState private var fieldFocused: Bool

    init(words: [String], save: @escaping ([String]) -> Void, cancel: @escaping () -> Void) {
        _words = State(initialValue: words)
        self.save = save
        self.cancel = cancel
    }

    var body: some View {
        DialogSheet(title: "Vocabulary", width: AppLayout.dictationWordsSheetWidth, actions: [
            DialogAction("Cancel", kind: .cancel, action: cancel),
            DialogAction("Save", kind: .prominent) {
                add()
                save(words)
            },
        ]) {
            VStack(alignment: .leading, spacing: SH.Space.l) {
                Text("Names and terms dictation should spell the way you do. One word or phrase each.")
                    .font(.sh(.caption)).foregroundStyle(Color.sh.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                TextField("Add a word", text: $adding, prompt: Text("Add a word, then ↩").foregroundStyle(Color.sh.textTertiary))
                    .textFieldStyle(.sh(mono: true))
                    .focused($fieldFocused)
                    .onSubmit(add)
                    .onAppear { fieldFocused = true }
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(Array(words.enumerated()), id: \.offset) { index, word in
                            HStack(spacing: SH.Space.m) {
                                Text(word).font(.sh(.mono)).foregroundStyle(Color.sh.textPrimary).lineLimit(1)
                                Spacer(minLength: SH.Space.m)
                                Button { words.remove(at: index) } label: { Image(systemName: "xmark").font(.sh(.caption)) }
                                    .buttonStyle(.shIcon(size: SH.Height.controlS))
                                    .accessibilityLabel("Remove \(word)")
                            }
                            .frame(minHeight: SH.Height.controlM)
                            .overlay(alignment: .top) { if index > 0 { SHHairline() } }
                        }
                    }
                }
                .frame(maxHeight: AppLayout.dictationWordsListHeight)
                if words.isEmpty {
                    Text("No words yet.").font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
                }
            }
        }
    }

    private func add() {
        let new = DictationSettings.vocabulary(from: adding)
        adding = ""
        words = DictationSettings.vocabulary(from: (words + new).joined(separator: "\n"))
    }
}
