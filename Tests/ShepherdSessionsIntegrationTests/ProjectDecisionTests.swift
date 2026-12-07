import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

@Suite("Project decision cards", .integrationTimeLimit)
struct ProjectDecisionTests {
    typealias Rig = ProjectRuntimeTests.Rig

    /// A Project whose coordinator has taken the person's first message and gone idle.
    private func started(_ r: Rig, script: [String: Any] = [:]) async throws -> (Project, AgentID) {
        let p = try await r.create()
        try JSONSerialization.data(withJSONObject: ["prompts": script])
            .write(to: r.host.dir.appendingPathComponent("logical-projects/\(p.id)/project-script.json"))
        let first = UUID()
        let coordinator = try #require(try await r.perform(p.id, .message(operationID: first, text: "Plan the cache")).coordinatorAgentID)
        try await eventually("first turn consumed and settled") {
            try await r.host.server.enqueue {
                r.host.server.state.projects.first?.messages.first { $0.id == first }?.phase == .delivered
                    && r.host.server.projectPromptInFlight[coordinator] == nil
            }
        }
        return (p, coordinator)
    }

    private func ask(_ r: Rig, _ p: Project, _ coordinator: AgentID, _ operation: UUID) async throws -> ProjectDecision {
        let result = try await r.host.server.projectTool(agentID: coordinator, projectID: p.id, expectedRevision: 0,
            request: .askDecision(operationID: operation, question: "Which store should the cache use?",
                                  options: [.init(label: "SQLite", tradeoff: "One file; slower bulk writes"), .init(label: "Flat files")],
                                  recommended: "SQLite"))
        return try #require(result.decisions.first { $0.id == operation })
    }

    @Test func anAnswerOnTheCardWakesTheCoordinatorAsThePersonsOwnReply() async throws {
        let r = try Rig(); defer { r.stop() }
        let decisionID = UUID(), answerID = UUID()
        let expected = SessionServer.decisionAnswerText(
            ProjectDecision(id: decisionID, question: "Which store should the cache use?", options: []), option: "SQLite", words: nil)
        // The coordinator holds the turn the answer starts, so its proof can be read while that turn is current.
        let (p, coordinator) = try await started(r, script: [expected: [["wait": "answer-read"]]])
        let decision = try await ask(r, p, coordinator, decisionID)
        #expect(decision.phase == .open && decision.recommended == "SQLite" && decision.options.count == 2)
        // Only the person answers; only the coordinator asks.
        await #expect(throws: LogicalProjectsError.self) {
            try await r.host.server.projectTool(agentID: coordinator, projectID: p.id, expectedRevision: 0,
                request: .answerDecision(operationID: UUID(), decisionID: decisionID, option: "SQLite"))
        }
        await #expect(throws: LogicalProjectsError.self) {
            try await r.perform(p.id, .askDecision(operationID: UUID(), question: "Forged?", options: [.init(label: "A"), .init(label: "B")]))
        }
        // An option the card didn't offer, or words where the card takes none, never becomes an answer.
        await #expect(throws: LogicalProjectsError.self) { try await r.perform(p.id, .answerDecision(operationID: UUID(), decisionID: decisionID, option: "Postgres")) }
        await #expect(throws: LogicalProjectsError.self) { try await r.perform(p.id, .answerDecision(operationID: UUID(), decisionID: decisionID, text: "Either")) }

        let answered = try await r.perform(p.id, .answerDecision(operationID: answerID, decisionID: decisionID, option: "SQLite"))
        let stored = try #require(answered.decisions.first { $0.id == decisionID })
        #expect(stored.phase == .answered && stored.chosenOption == "SQLite" && stored.answerMessageID == answerID)
        let message = try #require(answered.messages.first { $0.id == answerID })
        #expect(message.humanSubmitted == true && message.source == nil && message.decisionID == decisionID && message.text == expected)

        // The wake: the coordinator's next prompt is that message, carrying the decision ID and the chosen option, and while its
        // turn runs the owner proves it the person's own reply, exactly as a worker question's chat answer is proven.
        let agent = try #require(r.agents.current[coordinator])
        try await eventually("coordinator woken by the answer") {
            agent.stdin("prompt").contains { ($0["message"] as? String) == expected }
        }
        #expect(expected.contains("Decision ID: \(decisionID.uuidString.lowercased())") && expected.contains("Chosen option: SQLite"))
        try await eventually("answer is the current turn's human reply") {
            try await r.host.server.enqueue {
                guard let project = r.host.server.state.projects.first else { return false }
                return r.host.server.projectHumanReply(project, coordinator: coordinator)?.id == answerID
            }
        }
        try Data().write(to: r.host.dir.appendingPathComponent("logical-projects/\(p.id)/answer-read"))
        // A second answer to a settled decision is refused.
        await #expect(throws: LogicalProjectsError.self) { try await r.perform(p.id, .answerDecision(operationID: UUID(), decisionID: decisionID, option: "Flat files")) }
    }

    @Test func aClosedDecisionRefusesALateAnswer() async throws {
        let r = try Rig(); defer { r.stop() }
        let (p, coordinator) = try await started(r)
        let decisionID = UUID(), close = UUID()
        _ = try await ask(r, p, coordinator, decisionID)
        let closed = try await r.host.server.projectTool(agentID: coordinator, projectID: p.id, expectedRevision: 0,
            request: .closeDecision(operationID: close, decisionID: decisionID, reason: .superseded, note: "The person chose in chat"))
        let decision = try #require(closed.decisions.first { $0.id == decisionID })
        #expect(decision.phase == .closed && decision.closure == .superseded && decision.closeNote == "The person chose in chat")
        #expect(decision.prompt.blocked == "Closed · Superseded: The person chose in chat")
        // Retrying the same close is a replay, not a second close.
        _ = try await r.host.server.projectTool(agentID: coordinator, projectID: p.id, expectedRevision: 0,
            request: .closeDecision(operationID: close, decisionID: decisionID, reason: .superseded, note: "The person chose in chat"))

        let late = UUID()
        await #expect {
            try await r.perform(p.id, .answerDecision(operationID: late, decisionID: decisionID, option: "SQLite"))
        } throws: { ($0 as? LogicalProjectsError)?.code == "decision_settled" }
        let current = try #require(r.host.server.state.projects.first)
        #expect(!current.messages.contains { $0.id == late || $0.decisionID == decisionID })
        #expect(current.decisions.first { $0.id == decisionID }?.chosenOption == nil)
        // The card stays, closed and saying why, until the person writes again.
        #expect(current.decisionCards.map(\.id) == [decisionID])
        let next = try await r.perform(p.id, .message(operationID: UUID(), text: "Go with SQLite"))
        #expect(next.decisionCards.isEmpty)
    }
}
