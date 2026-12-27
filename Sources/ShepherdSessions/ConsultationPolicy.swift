import Foundation
import ShepherdProtocol
import ShepherdRemote

enum ConsultationPolicy {
    // The caller selects a key, never the text, possible answers or authority.
    // These preferences only affect the worker's own report, not actions on a project.
    enum Routine: String {
        case format = "report.format"
        case order = "report.order"

        init?(request: WorkerConsultation.Prompt) {
            guard request.details == nil, request.options.isEmpty, request.pictures.isEmpty else { return nil }
            self.init(rawValue: request.question)
        }

        var prompt: WorkerConsultation.Prompt {
            switch self {
            case .format:
                return .init(question: "Which format for the worker report?", details: nil,
                             options: ["Bullets", "Table"], pictures: [])
            case .order:
                return .init(question: "Which section first in the worker report?", details: nil,
                             options: ["Findings", "Checks"], pictures: [])
            }
        }

        func advice(_ choice: String) -> String? {
            guard let index = prompt.options.indices.first(where: { String($0 + 1) == choice }) else { return nil }
            return prompt.question + " " + prompt.options[index]
        }
    }

    // Screening a human card is NOT authority to send anything to a lead.
    static func permits(_ prompt: WorkerConsultation.Prompt) -> Bool {
        guard prompt.valid, prompt.pictures.allSatisfy(safePicture) else { return false }
        let fields = [prompt.question, prompt.details ?? ""] + prompt.options + prompt.pictures
        guard fields.allSatisfy(safeText), safeText(fields.joined(separator: " ")) else { return false }
        // A missing option name would make NativeQuestionOption fall back to the description.
        let shown = offered(prompt)
        let names = NativeQuestionOption.options(shown).map(\.title)
        // Reject ambiguous pictured names rather than quote any remaining description.
        if prompt.pictures.contains(where: { !$0.isEmpty }),
           names.contains(where: { $0.hasPrefix(":") || $0.contains(": ") }) { return false }
        guard shown.allSatisfy({ !$0.hasPrefix("\n") }),
              names.allSatisfy({ !$0.isEmpty && !$0.lowercased().hasSuffix("(recommended)") }) else { return false }
        return Set(names).count == names.count && names.allSatisfy { !$0.contains(where: \.isNewline) }
    }

    static func offered(_ prompt: WorkerConsultation.Prompt) -> [String] {
        KestrelAsk.offered(prompt.options, pictures: prompt.pictures.contains { !$0.isEmpty }, recommended: nil).options
    }

    // Do not forward absolute paths, dot components, URLs, queries, encodings or arbitrary files.
    // Actual reads still go through the worker-scoped renderer and its symlink/root checks.
    private static func safePicture(_ value: String) -> Bool {
        if value.isEmpty { return true }
        guard value.range(of: #"^(?:[A-Za-z0-9_-][A-Za-z0-9 _.-]*/)*[A-Za-z0-9_-][A-Za-z0-9 _.-]*\.(?:png|jpe?g|webp|heic|dc\.html)(?:@-?\d{1,6}(?:\.\d+)?,-?\d{1,6}(?:\.\d+)?,\d{1,6}(?:\.\d+)?,\d{1,6}(?:\.\d+)?)?\z"#,
                          options: [.regularExpression, .caseInsensitive]) != nil else { return false }
        if let at = value.firstIndex(of: "@"), QuestionPictures.parseCrop(String(value[at...])) == nil { return false }
        return !value.contains("..")
    }

    static func safeText(_ raw: String) -> Bool {
        let text = raw.precomposedStringWithCompatibilityMapping
        guard !text.unicodeScalars.contains(where: {
            $0.properties.generalCategory == .format || (CharacterSet.controlCharacters.contains($0) && !"\n\t".unicodeScalars.contains($0))
        }), NativeRedaction.projectData(text) == text else { return false }
        // Names and values in worker-provided descriptions are just as unsafe as the headline.
        // Reject assignments regardless of the identifier (including camelCase).
        guard !text.contains("="),
              text.range(of: #"(?i)(?:secret|password|passphrase|token|credential|apiKey|privateKey|accessKey)"#,
                         options: .regularExpression) == nil else { return false }
        let lower = text.lowercased()
        guard lower.range(of: #"(?:[a-z][a-z0-9+.-]*://|(?:^|[\s="'(])(?:/|~[/\\]|[a-z]:[/\\])|\.\.[/\\]|(?:^|[\s/])\.(?:env|ssh|aws|gnupg|netrc)|[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}|(?:gh[pousr]_|github_pat_|sk-|xox[baprs]-|akia|asia|eyj)[a-z0-9_.-]{5,}|[a-z0-9_+=-]{40,})"#,
                          options: .regularExpression) == nil else { return false }
        let words = lower.replacingOccurrences(of: #"[\W_]+"#, with: " ", options: .regularExpression)
        return words.range(of: #"\b(?:pass(?:word|phrase|code|key)s?|pwd|credentials?|secrets?|tokens?|bearer|api ?keys?|private ?keys?|keychain|cookies?|otp|mfa|2fa|ssh|sudo|root|admin(?:istrator)?|sensitive|confidential|personal data|access|permissions?|consent|auth\w*|approv\w*|allow\w*|grant\w*|destruct\w*|delet\w*|remov\w*|erase\w*|wipe\w*|purge\w*|drop|overwrite|destroy\w*|reset|force push|rm|bypass|override|resume|unblock|hold|stop|original user|user only|only the (?:person|user)|may i|can i|proceed|go ahead|deploy|publish|purchase|payment|sign in|unlock|disable|execute|run as|production|merge|push to|send to|upload|share my)\b"#,
                           options: .regularExpression) == nil
    }
}
