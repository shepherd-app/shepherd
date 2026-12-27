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

    @Test func onlyHostCatalogChoicesCanBeRelayed() {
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
        let space = SpaceID(), earlier = AgentID(), now = Date(timeIntervalSince1970: 12)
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
            switch ConsultationPolicy.route(prompt, worker: worker, lead: lead, item: item) {
            case .fact(let value): return value
            case .human: return nil
            case .routine: Issue.record("Sent project data to a model"); return nil
            }
        }
        #expect(ConsultationPolicy.assignmentFact(.review, lead: lead, item: item) == .review(first))
        #expect(ConsultationPolicy.assignmentFact(.base, lead: lead, item: item) == .needsPerson)
        #expect(ConsultationPolicy.guidance(.pinnedBase, commit: "accessToken=synthetic") == nil)
        #expect(ConsultationPolicy.guidance(.pinnedBase, commit: String(repeating: "a", count: 40)) != nil)
        #expect(fact("work.base")?.contains("W1") == true)
        #expect(fact("review.target")?.contains("W1") == true)
        #expect(fact("tests.scope")?.contains("without editing") == true)
        #expect(fact("build.contention")?.contains("shared build queue") == true)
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
