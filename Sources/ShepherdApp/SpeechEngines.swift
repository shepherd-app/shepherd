import Foundation
import ShepherdSpeech

/// The engine each part of the Mac uses. Screen capture uses dictation's chosen model while Dictation is on and that
/// model is on this Mac (Settings ▸ Experiments ▸ Dictation says so); otherwise, as before, Apple Speech.
@MainActor
enum SpeechToText {
    /// A capture in `locale`: Parakeet when Dictation uses it, it is on this Mac and it knows the language.
    static func captureEngine(locale: Locale, preferences: DictationPreferences? = nil,
                              parakeet: ParakeetDownload? = nil) -> any SpeechToTextEngine {
        let settings = (preferences ?? .shared).settings
        let parakeet = parakeet ?? .shared
        if settings.enabled, settings.engine == .parakeet, ParakeetEngine.supports(locale), ParakeetModel.isInstalled(in: parakeet.root) {
            return ParakeetEngine(timedWords: true)
        }
        return AppleSpeechEngine(downloadsMissingModel: true)
    }

    /// Apple Speech, for the capture page's language row and its model download.
    static func apple() -> any SpeechToTextEngine { AppleSpeechEngine(downloadsMissingModel: true) }
}

extension SpeechModelState {
    /// What Settings ▸ Experiments ▸ Screen capture says next to the language.
    var note: String? {
        switch self {
        case .installed: nil
        case .downloadable: "Its speech model isn't on this Mac yet. Download gets it from Apple"
        case .downloading: "Downloading its speech model. Captures have no words until it's done"
        case .unsupported: "This Mac can't transcribe this language"
        }
    }
}
