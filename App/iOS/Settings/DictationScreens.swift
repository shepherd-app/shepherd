import SwiftUI
import ShepherdUI
import ShepherdSpeech

/// Settings ▸ Experiments ▸ Dictation on this iPhone or iPad (DictationPhoneSettings, -Needed, -Downloading): the
/// switch and what happens when you stop; the speech model (Parakeet, downloaded here and only here, or Apple Speech)
/// and its language; the vocabulary. Pressing the mic before Parakeet is on this device opens this page.
struct DictationScreen: View {
    var preferences: DictationPreferences = .shared
    var apple: AppleSpeechModel = .shared
    @Environment(MobileHosts.self) private var hosts
    var parakeet: ParakeetDownload = .shared
    @State private var languages: [SpeechLanguage] = []

    private var settings: DictationSettings { preferences.settings }
    private static var device: String { UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone" }

    var body: some View {
        SettingsPageScaffold("Dictation") {
            SettingsCard {
                SettingsSwitchRow("Dictation", note: "The mic in the composer", isOn: settings.enabled) { preferences.settings.enabled = $0 }
                SettingsControlRow("When you stop") {
                    SettingsPicker("When you stop", selection: settings.whenStopped, options: DictationStopAction.allCases, title: \.shortTitle) {
                        preferences.settings.whenStopped = $0
                    }
                }
            }
            SettingsSection("Speech model") {
                if let callout { DictationCallout(text: callout).shTransition(.content) }
                SettingsCard {
                    parakeetRow
                    appleRow
                    SettingsControlRow("Language") {
                        SettingsPicker("Language", selection: settings.language ?? "", options: [""] + languages.map(\.identifier),
                                       title: { id in id.isEmpty ? "Automatic" : languages.first { $0.identifier == id }?.name ?? id }) {
                            preferences.settings.language = $0.isEmpty ? nil : $0
                        }
                    }
                }
            }
            SettingsSection("Words to know") {
                SettingsCard {
                    NavigationLink {
                        DictationVocabularyScreen(preferences: preferences)
                    } label: {
                        SettingsRow("Vocabulary", subtitle: DictationSettings.vocabularySummary(settings.vocabulary) ?? "Names to spell the way you do")
                    }
                    .buttonStyle(.shRow(radius: 0))
                }
                SettingsFootnote("Speech is turned into text on this \(Self.device) and never leaves it. The vocabulary is shared with your Macs. "
                                 + "Parakeet listens for words of three letters or more.")
            }
        }
        .shAnimation(.content, value: parakeet.state)
        .task { await MobileDictation.shared.syncVocabulary(hosts.hosts) }
        .task(id: "\(settings.engine.rawValue)/\(settings.language ?? "")") {
            parakeet.refresh()
            await apple.refresh(settings.language)
            languages = await DictationEngines.engine(for: settings.engine).languages()
        }
    }

    private var callout: String? {
        if settings.engine == .apple {
            switch apple.state {
            case .downloadable?: return "Dictation needs Apple's speech model for this language on this \(Self.device) first. Download it, or pick Parakeet."
            case .downloading?: return "Dictation works as soon as the download finishes."
            case .unsupported?: return "Apple Speech doesn't transcribe this language. Pick another language, or Parakeet."
            default: return nil
            }
        }
        switch parakeet.state {
        case .notDownloaded, .failed: return "Dictation needs Parakeet on this \(Self.device) first. Download it, or pick Apple Speech to start now."
        case .downloading: return "Dictation works as soon as the download finishes."
        case .installed: return nil
        }
    }

    private var parakeetRow: some View {
        Button { preferences.settings.engine = .parakeet } label: {
            HStack(spacing: SH.Space.l) {
                VStack(alignment: .leading, spacing: SH.Space.xxs) {
                    Text(DictationEngineChoice.parakeet.title).font(.sh(.ui, weight: .medium)).foregroundStyle(Color.sh.textPrimary)
                    Text("Fastest and most accurate. 25 languages").font(.shSans(MobileLayout.settingsCaptionSize))
                        .foregroundStyle(Color.sh.textSecondary)
                    switch parakeet.state {
                    case .notDownloaded:
                        Button("Download, \(DictationText.size(ParakeetModel.downloadBytes))") { parakeet.download() }
                            .buttonStyle(.settingsPill(.dark))
                            .padding(.top, SH.Space.s)
                    case .failed(let reason):
                        Text(reason).font(.shSans(MobileLayout.settingsCaptionSize)).foregroundStyle(Color.sh.failed)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Download, \(DictationText.size(ParakeetModel.downloadBytes))") { parakeet.download() }
                            .buttonStyle(.settingsPill(.dark))
                            .padding(.top, SH.Space.s)
                    case .downloading(let done, let total, let left):
                        Text("\(DictationText.progress(done, of: total)) on this \(Self.device). Keep Shepherd open on Wi-Fi."
                             + (DictationText.timeLeft(left).map { " \($0.prefix(1).uppercased() + $0.dropFirst())." } ?? ""))
                            .font(.shSans(MobileLayout.settingsCaptionSize)).foregroundStyle(Color.sh.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                        ProgressView(value: Double(done), total: Double(total))
                            .progressViewStyle(.shBar(tint: Color.sh.textPrimary))
                            .padding(.top, SH.Space.s)
                        Button("Cancel") { parakeet.cancel() }.buttonStyle(.settingsLink(.dim))
                            .accessibilityLabel("Cancel the Parakeet download")
                    case .installed(let bytes):
                        Text("On this \(Self.device), \(DictationText.size(bytes))").font(.shSans(MobileLayout.settingsCaptionSize))
                            .foregroundStyle(Color.sh.done)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if settings.engine == .parakeet { chosenMark }
            }
            .padding(.horizontal, MobileLayout.settingsRowInset)
            .padding(.vertical, MobileLayout.settingsRowPadding)
            .frame(maxWidth: .infinity, minHeight: MobileLayout.settingsRowHeight, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.shRow(radius: 0))
        .accessibilityAddTraits(settings.engine == .parakeet ? .isSelected : [])
    }

    /// Apple Speech with its model's real state for the language: Download while it isn't here (DictationPhoneSettingsNeeded's
    /// shape), its progress while it comes.
    private var appleRow: some View {
        let state = apple.state
        return Button { preferences.settings.engine = .apple } label: {
            HStack(spacing: SH.Space.l) {
                VStack(alignment: .leading, spacing: SH.Space.xxs) {
                    Text(DictationEngineChoice.apple.title).font(.sh(.ui, weight: .medium)).foregroundStyle(Color.sh.textPrimary)
                    Text(state == .downloadable || state == .downloading ? "Built in. Apple's model for this language downloads first"
                         : state == .unsupported ? "Built in. Doesn't transcribe this language" : "Built in, nothing to download")
                        .font(.shSans(MobileLayout.settingsCaptionSize)).foregroundStyle(Color.sh.textSecondary)
                    if let problem = apple.problem {
                        Text(problem).font(.shSans(MobileLayout.settingsCaptionSize)).foregroundStyle(Color.sh.failed)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if state == .downloadable {
                        Button("Download") { Task { await apple.download(settings.language) } }
                            .buttonStyle(.settingsPill(.dark))
                            .padding(.top, SH.Space.s)
                            .accessibilityLabel("Download Apple's speech model")
                    } else if state == .downloading {
                        SHBusyLabel("Getting it from Apple…").padding(.top, SH.Space.xs)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if settings.engine == .apple { chosenMark }
            }
            .padding(.horizontal, MobileLayout.settingsRowInset)
            .padding(.vertical, MobileLayout.settingsRowPadding)
            .frame(maxWidth: .infinity, minHeight: MobileLayout.settingsRowHeight, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.shRow(radius: 0))
        .accessibilityAddTraits(settings.engine == .apple ? .isSelected : [])
    }

    private var chosenMark: some View {
        Image(systemName: "checkmark").font(.sh(.ui, weight: .semibold)).foregroundStyle(Color.sh.textPrimary).accessibilityHidden(true)
    }
}

/// A gray note over a card (DictationPhoneSettingsNeeded): what the page needs from you.
private struct DictationCallout: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.sh(.ui, weight: .regular))
            .foregroundStyle(Color.sh.textPrimary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, SH.Space.l)
            .padding(.horizontal, MobileLayout.settingsRowInset)
            .background(Color.sh.bgSunken, in: RoundedRectangle(cornerRadius: MobileLayout.settingsCardRadius))
    }
}

/// Vocabulary: the words, each removable, and a field that adds one.
struct DictationVocabularyScreen: View {
    var preferences: DictationPreferences = .shared
    @Environment(MobileHosts.self) private var hosts
    @State private var adding = ""
    @FocusState private var focused: Bool

    var body: some View {
        let words = preferences.settings.vocabulary
        SettingsPageScaffold("Vocabulary", lead: "Names and terms dictation should spell the way you do. One word or phrase each.") {
            SettingsCard {
                TextField("Add a word", text: $adding)
                    .font(.sh(.code))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .focused($focused)
                    .onSubmit(add)
                    .padding(.horizontal, MobileLayout.settingsRowInset)
                    .frame(minHeight: MobileLayout.settingsRowHeight)
                    .accessibilityLabel("Add a word")
                ForEach(Array(words.enumerated()), id: \.offset) { index, word in
                    HStack(spacing: SH.Space.l) {
                        Text(word).font(.sh(.code)).foregroundStyle(Color.sh.textPrimary).frame(maxWidth: .infinity, alignment: .leading)
                        Button {
                            var kept = words
                            kept.remove(at: index)
                            MobileDictation.shared.saveVocabulary(kept, hosts: hosts.hosts)
                        } label: {
                            Image(systemName: "xmark").font(.sh(.ui))
                        }
                        .buttonStyle(.shIcon)
                        .accessibilityLabel("Remove \(word)")
                    }
                    .padding(.horizontal, MobileLayout.settingsRowInset)
                    .frame(minHeight: MobileLayout.settingsRowHeight)
                }
            }
            if words.isEmpty { SettingsFootnote("No words yet.") }
        }
    }

    private func add() {
        let all = preferences.settings.vocabulary + DictationSettings.vocabulary(from: adding)
        MobileDictation.shared.saveVocabulary(all, hosts: hosts.hosts)
        adding = ""
        focused = true
    }
}
