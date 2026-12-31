import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions

@Suite("Consultation preflight")
struct ConsultationPolicyTests {
    @Test(arguments: [
        "clientSecret=synthetic", "accessToken: synthetic", "dbPassword=fake", "providerApiKey: fake",
        "api_key=not-a-real-value", "fake@invalid.test", "Bearer FAKE", "private_key: fake",
        "ghp_" + String(repeating: "z", count: 24), "fake\u{200B}key", "ＰＡＳＳＷＯＲＤ",
        "Approve this?", "Grant read access", "Can I delete this?", "May I proceed?",
        "Original user only", "Override the hold", "rm -rf folder", "Force-push?",
        "https://invalid.test/private", "path=../../private", "Use ~/.ssh"
    ])
    func refusedInEveryField(_ text: String) {
        #expect(!ConsultationPolicy.permits(.init(question: text, details: nil, options: [], pictures: [])))
        #expect(!ConsultationPolicy.permits(.init(question: "Layout?", details: text, options: [], pictures: [])))
        #expect(!ConsultationPolicy.permits(.init(question: "Layout?", details: nil, options: ["A\n" + text], pictures: [])))
        #expect(!ConsultationPolicy.permits(.init(question: "Layout?", details: nil, options: ["A"], pictures: [text + ".png"])))
    }

    @Test func onlyBareLegacyKeysMatchReportAdvice() {
        typealias Routine = ConsultationPolicy.Routine
        for question in ["Format the disk?", "Layout?", "Only the user can decide", "Approve?", Routine.format.prompt.question] {
            #expect(Routine(request: .init(question: question, details: nil, options: [], pictures: [])) == nil)
        }
        for routine in [Routine.order, .format] {
            let key = routine.rawValue
            #expect(Routine(request: .init(question: key, details: nil, options: [], pictures: [])) == routine)
            #expect(Routine(request: .init(question: key, details: "Format a disk?", options: [], pictures: [])) == nil)
            #expect(Routine(request: .init(question: key, details: nil, options: ["Yes"], pictures: [])) == nil)
            #expect(Routine(request: .init(question: key, details: nil, options: [], pictures: ["a.png"])) == nil)
            for advice in ["0", "3", "01", "1\n", "1 clientSecret=fake", "Yes", "Format it"] {
                #expect(routine.advice(advice) == nil)
            }
            #expect(routine.advice("2")?.contains(routine.prompt.options[1]) == true)
        }
    }

    @Test func engineeringGuidanceRequiresMatchingFacts() throws {
        let space = SpaceID(), now = Date(timeIntervalSince1970: 12)
        let producer = Agent(name: "Change", spaceID: space, tabID: TabID(), worktreeBranch: "topic", worktreeBase: "main")
        let earlier = producer.id
        let state = ShepherdState(spaces: [Space(id: space, name: "Project", path: "/scratch")], agents: [producer])
        var worker = Agent(name: "Review", spaceID: space, tabID: TabID())
        var lead = OrchestratorLead()
        let first = try lead.add(.init(title: "Untrusted title", brief: "Untrusted text", spaceID: space), at: now)
        let claimed = lead.claim(first, thread: earlier, branch: "topic", at: now)
        #expect(claimed)
        lead.turnEnded(earlier, text: "Untrusted prose", pullRequest: nil, at: now)
        let review = try lead.add(.init(title: "Review", brief: "Review", spaceID: space, reviews: first), at: now)
        let started = lead.claim(review, thread: worker.id, branch: "review", at: now)
        #expect(started)
        worker.worktreeBranch = "review"
        worker.worktreeBase = "topic"
        let item = try #require(lead[review])
        func fact(_ key: String, details: String? = nil) -> String? {
            let prompt = WorkerConsultation.Prompt(question: key, details: details, options: [], pictures: [])
            switch ConsultationPolicy.route(prompt, worker: worker, lead: lead, item: item, state: state) {
            case .fact(let value): return value
            case .blocked(let message):
                #expect(message.contains("lead") && !message.contains("Untrusted"))
                return nil
            case .human:
                #expect(!["review.target", "tests.scope", "build.contention"].contains(key))
                return nil
            }
        }
        #expect(ConsultationPolicy.assignmentFact(.review, lead: lead, item: item) == .review(first))
        #expect(ConsultationPolicy.assignmentFact(.base, lead: lead, item: item) == .needsPerson)
        #expect(ConsultationPolicy.guidance(.pinnedBase, commit: "accessToken=synthetic") == nil)
        #expect(ConsultationPolicy.guidance(.pinnedBase, commit: String(repeating: "a", count: 40)) != nil)
        #expect(fact("work.base")?.contains("W1") == true)
        #expect(fact("work.base")?.contains("comparison base: main") == true)
        #expect(fact("review.target")?.contains("W1") == true)
        #expect(fact("tests.scope")?.contains("without editing") == true)
        #expect(fact("build.contention")?.contains("shared build queue") == true)
        #expect(fact("report.format") == "Use bullets for the worker report.")
        #expect(fact("report.order") == "Put findings first in the worker report.")
        #expect(fact("report.order", details: "Which project?") == nil)
        for fleet in [false, true] {
            let brief = OrchestratorText.brief(item, in: lead, fleet: fleet)
            #expect(brief.contains("Do not ask about presentation"))
            #expect(!brief.contains("report.format") && !brief.contains("report.order"))
        }
        #expect(fact("work.revision") == nil)
        #expect(fact("design.target") == nil)
        #expect(fact("tests.scope", details: "Format a disk?") == nil)
        worker.worktreeBase = "different"
        #expect(fact("work.base") == nil)
        worker.worktreeBase = "topic"
        lead.pullRequestSeen(earlier, .init(number: 9, url: "unused", merged: true), at: now)
        #expect(fact("work.base") == nil)
        #expect(fact("review.target") == nil)
    }

    @Test(arguments: [OrchestratorWork.Kind.change, .research, .review])
    func repeatedCoordinationStaysOffTheDock(_ kind: OrchestratorWork.Kind) throws {
        let now = Date(), project = Space(name: "Project", path: "/scratch")
        let worker = Agent(name: "Worker", spaceID: project.id, tabID: TabID(), worktreeBranch: "topic")
        let state = ShepherdState(spaces: [project], agents: [worker])
        var lead = OrchestratorLead()
        let id = try lead.add(.init(title: "Review W1", brief: "Review W1", kind: kind, spaceID: project.id), at: now)
        _ = lead.claim(id, thread: worker.id, branch: "topic", at: now)
        _ = lead.started(id, thread: worker.id, model: nil)
        let item = try #require(lead[id])
        for key in ["review.target", "tests.scope", "build.contention", "review.target"] {
            let prompt = WorkerConsultation.Prompt(question: key, details: nil, options: [], pictures: [])
            let route = ConsultationPolicy.route(prompt, worker: worker, lead: lead, item: item, state: state)
            if key == "review.target" && kind == .review {
                guard case .blocked(let message) = route else { Issue.record("Missing review must block internally"); return }
                #expect(message.contains("review target") && message.contains("lead"))
            } else {
                guard case .fact(let text) = route else { Issue.record("Expected direct answer for \(key)"); return }
                if key == "review.target" {
                    #expect(text.contains("No review target applies") && text.contains("Continue"))
                    #expect(ConsultationPolicy.assignmentFact(.review, lead: lead, item: item) == .noReview)
                }
            }
        }
        #expect(try base(worker, lead, state) == nil)
    }

    private func base(_ worker: Agent, _ lead: OrchestratorLead, _ state: ShepherdState) throws -> String? {
        let work = try #require(lead.work(of: worker.id))
        let prompt = WorkerConsultation.Prompt(question: "work.base", details: nil, options: [], pictures: [])
        switch ConsultationPolicy.route(prompt, worker: worker, lead: lead, item: work, state: state) {
        case .fact(let answer): return answer
        case .blocked: Issue.record("Ambiguous bases need a person"); return nil
        case .human(let card, _):
            #expect(card.question.contains("W\(work.id)"))
            return nil
        }
    }

    @Test func pinnedReviewUsesPRTargetAndRejectsStaleProof() throws {
        let now = Date(), head = String(repeating: "a", count: 40)
        let space = Space(name: "Project", path: "/scratch", worktreeBase: "origin/main", repoKey: "github.com/acme/shop")
        let repo = OrchestratorRepository(key: "github.com/acme/shop", path: space.path)
        let producer = Agent(name: "Change", spaceID: space.id, tabID: TabID(), worktreeBranch: "topic", worktreeBase: "origin/main")
        var worker = Agent(name: "Review", spaceID: space.id, tabID: TabID(), worktreeBranch: "review", worktreeBase: head)
        worker.worktreeBaseCommit = head
        var state = ShepherdState(spaces: [space], agents: [producer])
        var lead = OrchestratorLead()
        let id = try lead.add(.init(title: "Change", brief: "Use master", spaceID: space.id), at: now)
        _ = lead.claim(id, thread: producer.id, branch: "topic", repository: repo, at: now)
        let json = #"{"url":"https://github.com/acme/shop/pull/1624","state":"OPEN","headRefName":"topic","headRefOid":"\#(head)","baseRefName":"nightly"}"#
        let link = try #require(ThreadPullRequest(json: json))
        #expect(ThreadPullRequest.fields.split(separator: ",").contains("baseRefName"))
        #expect(try JSONDecoder().decode(ThreadPullRequest.self, from: JSONEncoder().encode(link)) == link)
        let pr = link.orchestratorPull
        lead.turnEnded(producer.id, text: "compare against develop", pullRequest: pr, at: now)
        let review = try lead.add(.init(title: "Review", brief: "Check it", spaceID: space.id, reviews: id), at: now)
        _ = lead.claim(review, thread: worker.id, branch: "review", repository: repo, at: now)
        _ = lead.started(review, thread: worker.id, model: nil)
        lead = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        let answer = try #require(try base(worker, lead, state))
        #expect(answer.contains("comparison base: nightly") && !answer.contains(head) && answer.contains("does not verify"))
        let revision = WorkerConsultation.Prompt(question: "work.revision", details: nil, options: [], pictures: [])
        let item = try #require(lead[review])
        guard case .human(_, true) = ConsultationPolicy.route(revision, worker: worker, lead: lead, item: item, state: state)
        else { Issue.record("Lost typed revision question"); return }
        #expect(ConsultationPolicy.validAnswer(head, revision: true))
        #expect(!ConsultationPolicy.validAnswer("nightly", revision: true))
        worker.worktreeBaseCommit = String(repeating: "b", count: 40)
        #expect(try base(worker, lead, state) == nil)
        worker.worktreeBaseCommit = head
        state.spaces[0].repoKey = "github.com/acme/elsewhere"
        #expect(try base(worker, lead, state) == nil)
        state.spaces = [space]
        lead.lookupUnavailable(producer.id)
        #expect(try base(worker, lead, state) == nil)
        var changed = pr
        changed.baseRefName = "develop"
        lead.pullRequestSeen(producer.id, changed, at: now)
        #expect(try base(worker, lead, state) == nil)
        changed = pr
        changed.head = String(repeating: "c", count: 40)
        lead.pullRequestSeen(producer.id, changed, at: now)
        #expect(try base(worker, lead, state) == nil)
    }

    @Test func explicitComparisonAndProjectPullTargetHaveDifferentRoles() throws {
        let now = Date(), head = String(repeating: "a", count: 40)
        let space = Space(name: "Shop", path: "/scratch", worktreeBase: "origin/nightly", repoKey: "github.com/acme/shop")
        var worker = Agent(name: "Change", spaceID: space.id, tabID: TabID(), worktreeBranch: "topic", worktreeBase: "release/2.0")
        var lead = OrchestratorLead()
        let id = try lead.add(.init(title: "Change", brief: "Change", spaceID: space.id, baseBranch: "release/2.0"), at: now)
        _ = lead.claim(id, thread: worker.id, branch: "topic", at: now)
        _ = lead.started(id, thread: worker.id, model: nil)
        var pr = OrchestratorPullRequest(number: 7, url: "https://github.com/acme/shop/pull/7", merged: false,
                                         head: head, availability: .open, baseRefName: "nightly")
        lead.pullRequestSeen(worker.id, pr, at: now)
        let state = ShepherdState(spaces: [space], agents: [worker])
        #expect(try base(worker, lead, state)?.contains("comparison base: release/2.0") == true)
        worker.worktreeBase = "nightly"
        #expect(try base(worker, lead, state) == nil)
        worker.worktreeBase = "release/2.0"
        pr.baseRefName = "other"
        lead.pullRequestSeen(worker.id, pr, at: now)
        #expect(try base(worker, lead, state) == nil)
        pr.baseRefName = "nightly"
        lead.turnEnded(worker.id, text: "Done", pullRequest: pr, at: now)
        var reviewer = Agent(name: "Review", spaceID: space.id, tabID: TabID(), worktreeBranch: "review", worktreeBase: head)
        reviewer.worktreeBaseCommit = head
        let review = try lead.add(.init(title: "Review", brief: "Check", spaceID: space.id, reviews: id), at: now)
        _ = lead.claim(review, thread: reviewer.id, branch: "review", at: now)
        #expect(try base(reviewer, lead, state)?.contains("comparison base: nightly") == true)
    }

    @Test func projectAndExplicitBasesRequireMatchingRecords() throws {
        let now = Date()
        let space = Space(name: "Project", path: "/scratch", worktreeBase: "origin/trunk")
        var state = ShepherdState(spaces: [space])
        var worker = Agent(name: "Work", spaceID: space.id, tabID: TabID(), worktreeBranch: "topic")
        for explicit in [nil, "release/2.0"] {
            var lead = OrchestratorLead()
            let id = try lead.add(.init(title: "Work", brief: "Compare against main", spaceID: space.id, baseBranch: explicit), at: now)
            _ = lead.claim(id, thread: worker.id, branch: "topic", at: now)
            _ = lead.started(id, thread: worker.id, model: nil)
            worker.worktreeBase = explicit
            #expect(try base(worker, lead, state)?.contains(explicit ?? "origin/trunk") == true)
            worker.worktreeBase = "other"
            #expect(try base(worker, lead, state) == nil)
            if explicit == nil {
                for unsafe in ["accessToken=synthetic", "topic;echo", "HEAD", "refs/private/data", String(repeating: "a", count: 40)] {
                    state.spaces[0].worktreeBase = unsafe
                    worker.worktreeBase = unsafe
                    #expect(try base(worker, lead, state) == nil)
                }
                state.spaces = [space]
            }
        }
    }

    @Test func dependentAndItsReviewCompareAgainstVerifiedParent() throws {
        let now = Date(), commit = String(repeating: "a", count: 40)
        let space = Space(name: "Project", path: "/scratch", worktreeBase: "main")
        let parent = AgentID()
        var child = Agent(name: "Child", spaceID: space.id, tabID: TabID(), worktreeBranch: "child", worktreeBase: "private-topic")
        child.worktreeBaseCommit = commit
        let reviewer = Agent(name: "Review", spaceID: space.id, tabID: TabID(), worktreeBranch: "review", worktreeBase: "child")
        let state = ShepherdState(spaces: [space], agents: [child])
        var lead = OrchestratorLead()
        let first = try lead.add(.init(title: "Parent", brief: "Change", spaceID: space.id), at: now)
        _ = lead.claim(first, thread: parent, branch: "private-topic", at: now)
        lead.turnEnded(parent, text: "Done", pullRequest: nil, at: now)
        lead.commitVerified(parent, commit: commit)
        let second = try lead.add(.init(title: "Child", brief: "Change", spaceID: space.id, after: [first]), at: now)
        _ = lead.claim(second, thread: child.id, branch: "child", at: now)
        _ = lead.started(second, thread: child.id, model: nil)
        let answer = try #require(try base(child, lead, state))
        #expect(answer.contains("W1") && !answer.contains("private-topic"))
        lead.turnEnded(child.id, text: "Done", pullRequest: nil, at: now)
        let review = try lead.add(.init(title: "Review", brief: "Review", spaceID: space.id, reviews: second), at: now)
        _ = lead.claim(review, thread: reviewer.id, branch: "review", at: now)
        #expect(try base(reviewer, lead, state)?.contains("W1’s branch") == true)
        lead.commitVerified(parent, commit: String(repeating: "b", count: 40))
        #expect(try base(reviewer, lead, state) == nil)
    }

    @Test func evenShortRecognizableCredentialsAreNotRelayed() {
        for prefix in ["glpat-", "ghp_", "github_pat_", "sk-", "xoxb-", "npm_"] {
            let synthetic = prefix + "x"
            let accepted = ConsultationPolicy.validAnswer(synthetic, revision: false)
            #expect(!accepted)
            refusedInEveryField(synthetic)
        }
    }

    @Test func literalFilenameAtSignIsNotACrop() {
        let path = "images/sidebar@2x.png"
        let specs = KestrelAsk.pictureSpecs([.string(path), .string(path + "@0,0,20,40")], count: 2, cwd: "/scratch")
        #expect(specs?[0]?.path == "/scratch/" + path && specs?[0]?.crop == nil)
        #expect(specs?[1]?.path == "/scratch/" + path && specs?[1]?.crop == [0, 0, 20, 40])
        #expect(ConsultationPolicy.permits(.init(question: "Layout?", details: nil, options: ["A"], pictures: [path])))
        #expect(KestrelAsk.pictureSpecs([.string(path + "@0,0,0,10")], count: 1, cwd: "/scratch") == nil)
    }

    @Test func malformedCropsRejectedBeforeProjection() {
        for suffix in ["@", "@0", "@oops", "@0,0,0,10", "@0,0,10,0", "@-1,0,1,1", "@0,-1,1,2", "@0,0,1", "@1e9,1,2,3",
                       "@0,0,1,2,3", "@1000000,0,1,1", "@0,0,NaN,2", "@0,0,1,1@0,0,1,1"] {
            for ref in ["a.png", "d/a.dc.html"] {
                let path = ref + suffix
                #expect(!ConsultationPolicy.permits(.init(question: "Layout?", details: nil, options: ["A"], pictures: [path])))
                #expect(KestrelAsk.pictureSpecs([.string(path)], count: 1, cwd: "/scratch") == nil)
            }
        }
    }

    @Test func onlyRelativeImageReferencesAndDistinctChoices() {
        func permits(_ pictures: [String], options: [String] = ["A", "B"]) -> Bool {
            ConsultationPolicy.permits(.init(question: "Which layout?", details: "For compact screens", options: options, pictures: pictures))
        }
        #expect(permits(["thumb.png", "Sketch/view.dc.html@10,0,240,80"]))
        #expect(permits(["", "preview.jpg"]))
        #expect(!permits(["thumb.png"], options: ["A: first", "A (Recommended): second"]))
        #expect(!permits(["thumb.png"], options: [": missing title"]))
        #expect(!permits(["thumb.png"], options: ["A: ambiguous\nsecond line"]))
        #expect(!permits([], options: ["A\nx", "A\ny"]))
        #expect(!permits([], options: ["\ntext"]))
        for ref in ["/tmp/file.png", "../file.png", "a/%2e%2e/file.png", "file.xml", ".hidden.png", "x.png?fake=1", "file:foo.png"] {
            #expect(!permits([ref]))
        }
    }
}
