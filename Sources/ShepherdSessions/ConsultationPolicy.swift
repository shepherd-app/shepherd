import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

enum ConsultationPolicy {
    typealias Routine = WorkerConsultation.Routine

    enum Route {
        case fact(String)
        case blocked(String)
        case routine(Routine)
        case human(WorkerConsultation.Prompt, revision: Bool = false)
    }

    /// These keys concern the desk's work allocation, never a person’s decision.
    static func coordinationBlocker(_ question: String) -> String? {
        let subject: String
        switch question {
        case "review.target": subject = "review target"
        case "tests.scope": subject = "test scope"
        case "build.contention": subject = "build activity"
        default: return nil
        }
        return "Cannot verify the \(subject). Report this blocker to the lead in your result. Do not guess, retry or ask the person. No permission was granted."
    }

    /// Resolve assignment facts in the same queue turn as admission. No model chooses
    /// a revision, test exemption or user preference. Never interpolate titles, briefs,
    /// unchecked refs or repository content into an answer.
    static func route(_ request: WorkerConsultation.Prompt, worker: Agent, lead: OrchestratorLead,
                      item: OrchestratorWork, state: ShepherdState) -> Route {
        if let blocker = coordinationBlocker(request.question),
           let intent = FleetFactRequest.Intent(rawValue: request.question) {
            guard request.details == nil, request.options.isEmpty, request.pictures.isEmpty else { return .blocked(blocker) }
            if intent == .review, item.kind == .review {
                guard reviewSource(worker, item: item, lead: lead, state: state) != nil else { return .blocked(blocker) }
            }
            guard let text = guidance(assignmentFact(intent, lead: lead, item: item), commit: nil) else { return .blocked(blocker) }
            return .fact(text)
        }
        guard request.details == nil, request.options.isEmpty, request.pictures.isEmpty else { return .human(request) }
        if let routine = Routine(request: request) { return .routine(routine) }
        func ask(_ question: String) -> Route {
            .human(.init(question: question, details: nil, options: [], pictures: []))
        }
        switch request.question {
        case "work.base":
            guard let base = comparisonBase(worker: worker, lead: lead, item: item, state: state) else {
                return ask("Which branch should W\(item.id) compare against? The project and checkout records don’t establish a single base.")
            }
            return .fact("Recorded " + base + " This does not verify a commit.")
        case "work.revision":
            return .human(.init(question: "Which exact revision should this worker check?",
                                details: "Enter a full 40- or 64-character hexadecimal commit ID. The host has not verified this revision.",
                                options: [], pictures: []), revision: true)
        case "design.target":
            return ask("Which design target should this worker follow? No target is recorded on the assignment.")
        default: return .human(request)
        }
    }

    private static func matches(_ work: OrchestratorWork, _ agent: Agent, in space: Space) -> Bool {
        guard work.spaceID == space.id, agent.spaceID == space.id, work.threadID == agent.id,
              work.placement?.remote == nil, agent.movedTo == nil,
              let branch = work.branch, !branch.isEmpty, agent.worktreeBranch == branch,
              agent.checkout.map({ $0.branch == branch }) ?? true else { return false }
        guard let repo = work.repository else { return true }
        return repo.key == space.repoKey && repo.path == (space.path as NSString).expandingTildeInPath
    }

    private static func reviewSource(_ worker: Agent, item: OrchestratorWork, lead: OrchestratorLead,
                                     state: ShepherdState) -> (OrchestratorWork, Agent)? {
        guard item.kind == .review, let id = item.reviews, id > 0, id < item.id,
              lead.isCurrentReviewer(item), let target = lead[id], target.kind == .change,
              let space = state.spaces.first(where: { $0.id == item.spaceID }),
              matches(item, worker, in: space), target.repository == item.repository,
              let producer = state.agents.first(where: { $0.id == target.threadID }),
              matches(target, producer, in: space) else { return nil }
        if let head = item.reviewingHead {
            guard validCommit(head), worker.worktreeBase == head, worker.worktreeBaseCommit == head,
                  let pinned = item.pinnedReview, let current = target.pullRequest,
                  FleetDispatch.reviewIdentityHolds(current: current, pinned: pinned),
                  pinned.baseRefName == nil || pinned.baseRefName == current.baseRefName else { return nil }
        } else {
            guard item.pinnedReview == nil, target.pullRequest == nil,
                  worker.worktreeBase == target.branch else { return nil }
        }
        return (target, producer)
    }

    /// A review starts *at* the submitted change. Only the producer's records
    /// can say what to compare it with. Never read an assignment's prose.
    private static func comparisonBase(worker: Agent, lead: OrchestratorLead, item: OrchestratorWork,
                                       state: ShepherdState) -> String? {
        guard let space = state.spaces.first(where: { $0.id == item.spaceID }) else { return nil }
        let change: OrchestratorWork
        let checkout: Agent
        if item.reviews != nil {
            guard let source = reviewSource(worker, item: item, lead: lead, state: state) else { return nil }
            (change, checkout) = source
        } else {
            guard item.kind != .review, matches(item, worker, in: space) else { return nil }
            change = item
            checkout = worker
        }

        let pullBase: String?
        if let pull = change.pullRequest {
            guard !pull.merged, pull.availability == .open || pull.availability == .draft,
                  let head = pull.head, validCommit(head), let base = pull.baseRefName,
                  let ref = ForgeItemRef(link: pull.url), ref.kind == .pullRequest, ref.number == pull.number,
                  ref.url == pull.url, "github.com/" + ref.repo.lowercased() == space.repoKey else { return nil }
            pullBase = base
        } else {
            pullBase = nil
        }
        func agrees(_ recorded: String, with branch: String) -> Bool {
            recorded == branch || recorded == "origin/" + branch
        }
        let prefix = item.reviews.map { "W\($0) " } ?? "worktree "
        let parents = change.after.compactMap { lead[$0] }
        guard parents.count == change.after.count else { return nil }
        let active = parents.filter { $0.state != .merged && $0.state != .done }
        if let parent = active.first {
            guard active.count == 1, change.baseBranch == nil, parent.spaceID == space.id,
                  parent.repository == change.repository, parent.placement?.remote == nil,
                  parent.state == .inReview, parent.pullRequest?.availability != .closed,
                  let branch = parent.branch, branch == checkout.worktreeBase,
                  let commit = lead.requiredCommit(of: change), commit == checkout.worktreeBaseCommit,
                  pullBase == nil || pullBase == branch else { return nil }
            return prefix + "comparison base: W\(parent.id)’s branch."
        }
        let base: String
        if let explicit = change.baseBranch {
            // The assignment can start from a release branch while its PR
            // targets the project default. A pinned review compares the PR.
            guard checkout.worktreeBase == explicit else { return nil }
            if let pullBase, !agrees(explicit, with: pullBase),
               space.worktreeBase.map({ agrees($0, with: pullBase) }) != true { return nil }
            base = item.reviews == nil ? explicit : (pullBase ?? explicit)
        } else if let pullBase {
            // A PR can deliberately target a branch other than the project default.
            base = pullBase
        } else {
            guard let recorded = checkout.worktreeBase ?? space.worktreeBase,
                  !parents.contains(where: { $0.branch == recorded }),
                  space.worktreeBase.map({ $0 == recorded }) ?? true else { return nil }
            // An arbitrary checkout ref alone is not a shareable project base.
            // Preserve the legacy public names only as a disclosure boundary,
            // never as candidates to select from when evidence is missing.
            if space.worktreeBase == nil {
                let name = recorded.hasPrefix("origin/") ? String(recorded.dropFirst(7)) : recorded
                guard ["main", "master", "nightly", "develop"].contains(name) else { return nil }
            }
            base = recorded
        }
        guard base != change.branch, base != worker.worktreeBranch,
              OrchestratorWork.validatedBaseBranch(base) == base, safeText(base),
              base.range(of: #"^[A-Za-z0-9][A-Za-z0-9._/-]{0,95}\z"#, options: .regularExpression) != nil,
              !base.hasPrefix("refs/"), !base.hasSuffix("/HEAD"), base != "HEAD" else { return nil }
        return prefix + "comparison base: \(base)."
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
            guard item.kind == .review else { return .noReview }
            guard let number = item.reviews, number > 0, number < item.id,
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
        case .noReview:
            return "No review target applies. Continue your assigned work."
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
