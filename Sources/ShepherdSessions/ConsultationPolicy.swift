import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

enum ConsultationPolicy {
    typealias Routine = WorkerConsultation.Routine

    enum Route {
        case fact(String)
        case routine(Routine)
        case human(WorkerConsultation.Prompt, revision: Bool = false)
    }

    /// Resolve assignment facts in the same queue turn as admission. No model chooses
    /// a revision, test exemption or user preference. Never interpolate titles, briefs,
    /// branch text or repository content into an answer.
    static func route(_ request: WorkerConsultation.Prompt, worker: Agent, lead: OrchestratorLead,
                      item: OrchestratorWork) -> Route {
        guard request.details == nil, request.options.isEmpty, request.pictures.isEmpty else { return .human(request) }
        if let routine = Routine(request: request) { return .routine(routine) }
        func ask(_ question: String) -> Route {
            .human(.init(question: question, details: nil, options: [], pictures: []))
        }
        switch request.question {
        case "work.base":
            let unknown = ask("Which comparison base should this worker use?")
            guard worker.spaceID == item.spaceID, let branch = item.branch, worker.worktreeBranch == branch,
                  let base = worker.worktreeBase else { return unknown }
            if let expected = lead.base(of: item) {
                guard expected == base, let parent = lead.work.first(where: { $0.branch == expected }),
                      parent.spaceID == item.spaceID, parent.state == .inReview,
                      item.reviews == parent.id || item.after.contains(parent.id) else { return unknown }
                return .fact("The recorded base is W\(parent.id)’s branch, still in review. This does not verify a commit.")
            }
            guard item.reviews == nil, item.after.allSatisfy({ lead[$0]?.state == .merged || lead[$0]?.state == .done }),
                  let known = ["main", "master", "nightly", "develop", "origin/main", "origin/master", "origin/nightly", "origin/develop"]
                    .first(where: { $0 == base }) else { return unknown }
            return .fact("Recorded worktree comparison base: \(known). This does not verify a commit.")
        case "review.target", "tests.scope", "build.contention":
            if let intent = FleetFactRequest.Intent(rawValue: request.question),
               let text = guidance(assignmentFact(intent, lead: lead, item: item), commit: nil) {
                return .fact(text)
            }
            return ask("Which work item should this review cover?")
        case "work.revision":
            return .human(.init(question: "Which exact revision should this worker check?",
                                details: "Enter a full 40- or 64-character hexadecimal commit ID. The host has not verified this revision.",
                                options: [], pictures: []), revision: true)
        case "design.target":
            return ask("Which design target should this worker follow? No target is recorded on the assignment.")
        default: return .human(request)
        }
    }

    /// Only typed facts cross a member link. The worktree base on a different Mac
    /// is not a local branch; both ledgers must agree on the starting commit.
    static func assignmentFact(_ intent: FleetFactRequest.Intent, lead: OrchestratorLead,
                               item: OrchestratorWork) -> FleetFactRequest.Answer {
        switch intent {
        case .viewer: return .needsPerson
        case .base:
            guard let commit = item.placement?.remote?.commit, validCommit(commit) else { return .needsPerson }
            return .pinnedBase
        case .review:
            guard item.kind == .review, let number = item.reviews, number > 0, number < item.id,
                  let target = lead[number], target.spaceID == item.spaceID, target.state == .inReview else { return .needsPerson }
            return .review(number)
        case .scope: return .scope(item.kind)
        case .contention:
            return .contention(lead.work.count { $0.id != item.id && $0.spaceID == item.spaceID && $0.state == .working })
        }
    }

    private static func validCommit(_ value: String) -> Bool {
        (value.utf8.count == 40 || value.utf8.count == 64) && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func guidance(_ answer: FleetFactRequest.Answer, commit: String?) -> String? {
        switch answer {
        case .viewerReady, .needsPerson: return nil
        case .pinnedBase:
            guard let commit, validCommit(commit) else { return nil }
            return "Recorded Fleet starting commit: \(commit). This does not verify the current checkout or a review head."
        case .review(let number):
            return "The assigned review target is W\(number). Review without editing. No commit is verified by this answer."
        case .scope(let kind):
            switch kind {
            case .change:
                return "Change assignment: start with the narrowest checks covering the change. Widen for crossed boundaries. Report actual results and gaps; repository requirements still apply."
            case .review:
                return "Review assignment: check the requested behavior and likely failure cases without editing. Report evidence and unverified gaps."
            case .research:
                return "Research assignment: inspect without changes. Cite file, line or source for each finding; no implementation or pull request."
            }
        case .contention(let others):
            return "Other active assignments in this project on this desk: \(others). This is not a build lock check. Wait in the shared build queue; do not bypass it, cancel other jobs or duplicate builds. Report blockers and unrun checks."
        }
    }

    // Screening a human card is NOT authority to send anything to a lead.
    static func permits(_ prompt: WorkerConsultation.Prompt) -> Bool {
        guard prompt.valid, prompt.pictures.allSatisfy(safePicture) else { return false }
        // The path grammar above permits @ only for a scale marker or crop.
        // Don't mistake a literal Retina suffix for an email address in prose.
        let references = prompt.pictures.map { $0.replacingOccurrences(of: "@", with: " ") }
        let fields = [prompt.question, prompt.details ?? ""] + prompt.options + references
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
        guard value.range(of: #"^(?:[A-Za-z0-9_-][A-Za-z0-9 _.-]*/)*[A-Za-z0-9_-][A-Za-z0-9 _.-]*(?:@[123]x)?\.(?:png|jpe?g|webp|heic|dc\.html)(?:@-?\d{1,6}(?:\.\d+)?,-?\d{1,6}(?:\.\d+)?,\d{1,6}(?:\.\d+)?,\d{1,6}(?:\.\d+)?)?\z"#,
                          options: [.regularExpression, .caseInsensitive]) != nil else { return false }
        if let at = value.lastIndex(of: "@"), value[at...].contains(","), QuestionPictures.parseCrop(String(value[at...])) == nil { return false }
        return !value.contains("..")
    }

    static func validAnswer(_ value: String, revision: Bool) -> Bool {
        guard value.utf8.count <= 2000 else { return false }
        if revision {
            // Only the host's typed revision question can accept a full object ID.
            return (value.utf8.count == 40 || value.utf8.count == 64) &&
                value.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
        }
        return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && safeText(value)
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
        guard lower.range(of: #"(?:[a-z][a-z0-9+.-]*://|(?:^|[\s="'(])(?:/|~[/\\]|[a-z]:[/\\])|\.\.[/\\]|(?:^|[\s/])\.(?:env|ssh|aws|gnupg|netrc)|[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}|(?:glpat-|gloas-|glrt-|glptt-|glft-|glcbt-|gh[pousr]_|github_pat_|sk-|xox[baprs]-|akia|asia|eyj|npm_|pypi-|hf_)|[a-z0-9_+=-]{40,})"#,
                          options: .regularExpression) == nil else { return false }
        let words = lower.replacingOccurrences(of: #"[\W_]+"#, with: " ", options: .regularExpression)
        return words.range(of: #"\b(?:pass(?:word|phrase|code|key)s?|pwd|credentials?|secrets?|tokens?|bearer|api ?keys?|private ?keys?|keychain|cookies?|otp|mfa|2fa|ssh|sudo|root|admin(?:istrator)?|sensitive|confidential|personal data|access|permissions?|consent|auth\w*|approv\w*|allow\w*|grant\w*|destruct\w*|delet\w*|remov\w*|erase\w*|wipe\w*|purge\w*|drop|overwrite|destroy\w*|reset|force push|rm|bypass|override|resume|unblock|hold|stop|original user|user only|only the (?:person|user)|may i|can i|proceed|go ahead|deploy|publish|purchase|payment|sign in|unlock|disable|execute|run as|production|merge|push to|send to|upload|share my)\b"#,
                           options: .regularExpression) == nil
    }
}
