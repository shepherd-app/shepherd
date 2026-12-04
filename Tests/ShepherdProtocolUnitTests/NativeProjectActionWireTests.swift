import Foundation
import Testing
import ShepherdCore
@testable import ShepherdProtocol

@Suite("Native Project action wire")
struct NativeProjectActionWireTests {
    private static let rows: [NativeThreadMessage] = {
        let id = ProjectID(rawValue: "11111111-1111-4111-8111-111111111111")
        let operation = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
        let task = ProjectTaskID(rawValue: "33333333-3333-4333-8333-333333333333")
        return [
            NativeProjectAction(projectID: id, revision: 9, operationID: operation, taskID: task),
            NativeProjectAction(projectID: id, revision: 9, operationID: operation, proposalID: operation),
        ].map { NativeThreadMessage(entryID: "tool", role: "toolResult", blocks: [], projectAction: $0) }
    }()
    static let wireReplies = rows.map { row in
        RemoteReply.nativeThread(id: 7, result: .snapshot(value: .init(piSessionID: "s", generation: "g", revision: 1,
            running: false, supportedActions: [], dialogsSupported: true, dialogs: [], messages: [row], provisional: [], clipped: false)))
    }

    @Test func actionIsAnOptionalTypedProjectionNotOpaqueToolDetails() throws {
        for (row, reply) in zip(Self.rows, Self.wireReplies) {
            #expect(try JSONDecoder().decode(NativeThreadMessage.self, from: JSONEncoder().encode(row)) == row)
            #expect(try Wire.roundTrip(reply) == reply)
        }
        let old = Data(#"{"entryID":"tool","role":"toolResult","blocks":[],"truncated":false}"#.utf8)
        #expect(try JSONDecoder().decode(NativeThreadMessage.self, from: old).projectAction == nil)
        for malformed in [#"{"projectID":"invalid"}"#, #""invalid""#, "null"] {
            let data = Data("{\"entryID\":\"tool\",\"role\":\"toolResult\",\"blocks\":[],\"truncated\":false,\"projectAction\":\(malformed)}".utf8)
            #expect(try JSONDecoder().decode(NativeThreadMessage.self, from: data).projectAction == nil)
        }
    }

    /// `project_create_design` answers as project_assign does (the owner's receipt in its text, the task in its details), so the
    /// conversation draws the design's card; a result whose receipt names another task, or a refusal, draws none.
    @Test func aStartedDesignIsATaskReference() throws {
        let project = "11111111-1111-4111-8111-111111111111", operation = "22222222-2222-4222-8222-222222222222"
        let task = "33333333-3333-4333-8333-333333333333"
        func receipt(_ taskID: String, error: Bool = false) -> NativeProjectAction? {
            let text = #"{"id":"\#(project)","revision":5,"designID":"\#(operation)","taskID":"\#(taskID)","status":"started","tasks":[{"id":"\#(taskID)","operationID":"\#(operation.uppercased())","title":"Pricing page"}]}"#
            let details: JSONValue = .object(["projectID": .string(project), "revision": .number(5), "operationID": .string(operation), "taskID": .string(task)])
            return NativeProjectAction.receipt(toolName: "project_create_design", details: details, content: [.text(text)], isError: error)
        }
        #expect(receipt(task)?.taskID == ProjectTaskID(rawValue: task))
        #expect(receipt("44444444-4444-4444-8444-444444444444") == nil)
        #expect(receipt(task, error: true) == nil)
    }
}
