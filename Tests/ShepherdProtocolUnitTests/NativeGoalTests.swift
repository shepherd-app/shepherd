import Foundation
import Testing
import ShepherdProtocol

@Suite("Goal wire and validation")
struct NativeGoalTests {
    static let id = "00000000-0000-0000-0000-000000000001"

    @Test(arguments: NativeGoalState.allCases)
    func everyGoalStateRoundTripsAndFormatsUsage(_ state: NativeGoalState) throws {
        let goal = NativeGoal(id: Self.id, text: "Tests pass without modifying the consumer", state: state,
                              elapsedSeconds: 400, tokensUsed: 71000, reason: "checking go test, go vet",
                              evidence: "entry-proof: 41 tests passed\twith full output\non the next line", summary: "41 tests passed")
        #expect(goal.isValid)
        #expect(try Wire.roundTrip(goal) == goal)
        #expect(goal.timeLabel == "6m 40s")
        if state == .working { #expect(goal.metaLabel == "71k tokens") }
        if state == .met { #expect(goal.metaLabel == "71k tokens · 41 tests passed") }
        if state == .paused { #expect(goal.metaLabel == "by you · 71k tokens") }
        if state == .checking || state == .needsYou { #expect(goal.metaLabel == "checking go test, go vet") }
        #expect(!goal.metaLabel.contains("entry-proof"))
        #expect(!goal.metaLabel.contains("\t"))
        #expect(!goal.metaLabel.contains("\n"))
        let widget = "SHEPHERD_GOAL:" + String(decoding: try JSONEncoder().encode(goal), as: UTF8.self)
        #expect(NativeGoal.readWidget(widget) == goal)
    }

    @Test func readyAndRestingGoalsRoundTripAndOlderClientsNeverSeeReady() throws {
        let ready = NativeGoal(id: Self.id, text: "", state: .ready)
        #expect(ready.isValid, "only Ready may carry no task")
        #expect(!NativeGoal(id: Self.id, text: "", state: .working).isValid)
        #expect(try Wire.roundTrip(ready) == ready)
        #expect(ready.forClient(readsReady: true) == ready)
        #expect(ready.forClient(readsReady: false) == nil)
        #expect(ready.detailLabel().isEmpty && ready.panelNote.isEmpty && !ready.isActive)

        let now = Date(timeIntervalSince1970: 1_000_000)
        var resting = NativeGoal(id: Self.id, text: "CI is green", state: .working, elapsedSeconds: 3960, tokensUsed: 412_000,
                                 deadline: (now.timeIntervalSince1970 + 22 * 3600 + 31 * 60) * 1000,
                                 restingUntil: (now.timeIntervalSince1970 + 600) * 1000, waitingFor: "CI on #482\nand more")
        #expect(resting.isValid && resting.isResting && resting.isActive)
        #expect(resting.forClient(readsReady: false) == resting, "an older client reads a resting goal as Working")
        #expect(resting.restingUntilDate == now.addingTimeInterval(600))
        #expect(resting.panelNote == "Waiting for CI on #482")
        #expect(resting.metaLabel == "waiting for CI on #482")
        #expect(resting.detailLabel(at: now) == "1h 6m worked · 412k tokens · 22h 31m left")
        // A restart pauses unattended work without blaming the user.
        var restarted = resting; restarted.state = .paused; restarted.reason = "paused when shepherd restarted · the clock stops"
        #expect(restarted.panelNote == "Paused when Shepherd restarted. Resume, or send a message, to carry on.")
        restarted.reason = "paused by you · the clock stops"
        #expect(restarted.panelNote == "Paused by you. Resume, or send a message, to carry on.")
        #expect(try Wire.roundTrip(resting) == resting)
        // A goal from a host before the fields decodes without them.
        let json = #"{"id":"00000000-0000-0000-0000-000000000001","revision":1,"text":"Tests pass","state":"working","elapsedSeconds":0,"tokensUsed":0}"#
        let older = try JSONDecoder().decode(NativeGoal.self, from: Data(json.utf8))
        #expect(older.deadline == nil && !older.isResting && older.detailLabel(at: now) == "0m 0s worked · 0 tokens")
        resting.state = .needsYou; resting.reason = "24h limit reached"
        #expect(resting.chipNote == "24h limit reached" && !resting.isResting)
    }

    @Test func malformedOrUnboundedWidgetsCannotBecomeGoalState() throws {
        #expect(NativeGoal.readWidget("SHEPHERD_GOAL:null") == nil)
        #expect(NativeGoal.readWidget("SHEPHERD_GOAL:{\"state\":\"met\"}") == nil)
        #expect(NativeGoal.readWidget("SHEPHERD_GOAL:" + String(repeating: "x", count: 32769)) == nil)
        var goal = NativeGoal(id: Self.id, text: "Tests pass", state: .working)
        goal.tokensUsed = -1
        #expect(!goal.isValid)
        goal.tokensUsed = 0
        goal.elapsedSeconds = .infinity
        #expect(!goal.isValid)
        #expect(!NativeGoalAction.set(text: " ").isValid)
        #expect(!NativeGoalAction.edit(text: String(repeating: "x", count: 32769)).isValid)
    }

    @Test func summaryIsAdditiveAndLegacyMetEvidenceNeverBecomesMetadata() throws {
        let json = #"{"id":"00000000-0000-0000-0000-000000000001","revision":1,"text":"Tests pass","state":"met","elapsedSeconds":0,"tokensUsed":71000,"evidence":"entry-proof: 41 tests passed\tmore proof\non another line"}"#
        let legacy = try JSONDecoder().decode(NativeGoal.self, from: Data(json.utf8))
        #expect(legacy.summary == nil)
        #expect(legacy.metaLabel == "71k tokens")
        #expect(try Wire.roundTrip(legacy) == legacy)
        var modern = legacy
        modern.summary = "41 tests passed"
        #expect(try Wire.roundTrip(modern).metaLabel == "71k tokens · 41 tests passed")
        modern.summary = String(repeating: "x", count: 41)
        #expect(!modern.isValid)
    }

    @Test func legacyHeadersAreOneLineIDFreeAndWordBoundedAndPausedAlwaysUsesItsClockMessage() {
        var goal = NativeGoal(id: Self.id, text: "Tests pass", state: .needsYou,
                              reason: "WAITING\tfor permission entryId proof\nDetailed feedback\twith raw proof")
        #expect(goal.metaLabel == "waiting for permission")
        goal.reason = "Waiting for permission \(Self.id) abcdef12 toolCallId call-1"
        #expect(goal.metaLabel == "waiting for permission")
        goal.reason = String(repeating: "remaining permission checks ", count: 20).trimmingCharacters(in: .whitespaces)
        #expect(goal.metaLabel.count <= 40)
        #expect(goal.reason!.hasPrefix(goal.metaLabel))
        #expect(goal.reason!.dropFirst(goal.metaLabel.count).first == " ")
        goal.state = .paused
        #expect(goal.metaLabel == "by you · 0 tokens")
        goal.text = "Edited while paused"
        #expect(goal.metaLabel == "by you · 0 tokens")
        goal.state = .checking; goal.reason = nil
        #expect(goal.metaLabel == "checking · commands unavailable")
        goal.reason = "checking read LedgerTests.swift"
        #expect(goal.metaLabel == "checking read LedgerTests.swift")
        goal.state = .met; goal.summary = "41\ttests passed entryId proof\nMore proof"
        #expect(goal.metaLabel == "0 tokens · 41 tests passed")
    }

    @Test func runtimeGeneratedSnapshotsSupplyAllFiveHumanMetadataLinesAndDisclosedProof() throws {
        struct Fixture: Decodable {
            struct Record: Decodable { let content: String; let details: JSONValue? }
            let goals: [NativeGoal]
            let records: [Record]
        }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: root.appendingPathComponent("Tests/Extensions/goal-runtime-fixtures.json")))
        // Ready has no task, time or metadata to supply (`readyAndRestingGoals…`).
        let described = NativeGoalState.allCases.filter { $0 != .ready }
        #expect(fixture.goals.count == described.count)
        #expect(Set(fixture.goals.map(\.state)) == Set(described))
        let expected: [String: String] = [
            "working": "71k tokens", "checking": "checking go test, go vet", "met": "104k tokens · 41 tests passed",
            "paused": "by you · 71k tokens", "needsYou": "the same test failed 3 times in a row",
        ]
        for goal in fixture.goals {
            #expect(goal.isValid)
            #expect(goal.timeLabel(at: Date(timeIntervalSince1970: (goal.runningSince ?? 0) / 1000)) == "6m 40s")
            #expect(goal.metaLabel == expected[goal.state.rawValue])
            #expect(try Wire.roundTrip(goal) == goal)
            for text in [goal.reason, goal.summary, goal.metaLabel].compactMap({ $0 }) {
                #expect(text.utf16.count <= 40)
                #expect(!text.contains("\t") && !text.contains("\n") && !text.contains("\r"))
                #expect(!text.contains(goal.id) && !text.contains("proof") && !text.contains("call-check-1"))
            }
        }
        let met = try #require(fixture.records.first?.content)
        let parts = met.components(separatedBy: "\n\nDetails:\n")
        #expect(parts.first == "Goal met · 41 tests passed")
        #expect(parts.count == 2)
        #expect(!met.contains("proof:"), "model-visible content never repeats raw proof")
        let details = try #require(fixture.records.first?.details)
        #expect(details["checkedBy"]?.stringValue == "fixture/worker")
        let proof = try #require(details["verdict"]?["evidence"]?.arrayValue)
        #expect(proof.count == 3)
        #expect(proof.allSatisfy { ($0["quote"]?.stringValue?.filter { !$0.isWhitespace }.count ?? 0) >= 24 })
        #expect(proof.contains { $0["requirementId"]?.stringValue == "r3" && $0["quote"]?.stringValue == "Consumer immutability regression passed." })
    }

    @Test(arguments: [NativeGoalAction.set(text: "tests pass"), .pause, .resume, .clear, .confirm,
                      .edit(text: "tests and lint pass")])
    func everyControlRoundTripsWithoutTurningItsTextIntoInstructions(_ action: NativeGoalAction) throws {
        let request = NativeThreadRequest.goal(expectedSessionID: "s", generation: "g", operationID: UUID(), action: action,
                                               expectedGoalID: Self.id, expectedGoalRevision: 3, expectedGoalState: .checking)
        #expect(try Wire.roundTrip(request) == request)
        #expect(action.command.hasPrefix("/shepherd-goal {"))
        let body = Data(action.command.dropFirst("/shepherd-goal ".count).utf8)
        #expect(try JSONSerialization.jsonObject(with: body) is [String: Any])
    }

    @Test func legacyBudgetFieldsAreIgnoredAndNeverSentByNewControls() throws {
        let legacy = try JSONDecoder().decode(NativeGoalAction.self, from: Data(#"{"edit":{"text":"Tests pass","timeLimitSeconds":120,"tokenLimit":1000,"clearTimeLimit":true}}"#.utf8))
        #expect(legacy == .edit(text: "Tests pass"))
        let fields = try #require(JSONSerialization.jsonObject(with: Data(legacy.command.dropFirst("/shepherd-goal ".count).utf8)) as? [String: Any])
        #expect(Set(fields.keys) == ["action", "text"])
        let goal = try JSONDecoder().decode(NativeGoal.self, from: Data("""
        {"id":"\(Self.id)","revision":1,"text":"Tests pass","state":"paused","elapsedSeconds":86400,"tokensUsed":999999,"timeLimitSeconds":1,"tokenLimit":1}
        """.utf8))
        #expect(goal.isValid && goal.tokensUsed == 999999 && goal.elapsedSeconds == 86400)
        let encoded = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(goal)) as? [String: Any])
        #expect(encoded["timeLimitSeconds"] == nil && encoded["tokenLimit"] == nil)
    }

    @Test func anActiveClockAdvancesLocallyAndStoppedStatesStayFrozen() throws {
        var goal = NativeGoal(id: Self.id, text: "Tests pass", state: .working, elapsedSeconds: 60, runningSince: 1_000_000)
        let date = Date(timeIntervalSince1970: 1005)
        #expect(goal.elapsed(at: date) == 65)
        #expect(goal.timeLabel(at: date) == "1m 5s")
        #expect(goal.clockStart == Date(timeIntervalSince1970: 940))
        #expect(goal.elapsed(at: Date(timeIntervalSince1970: 990)) == 60)
        goal.state = .paused
        #expect(goal.clockStart == nil && goal.elapsed(at: date) == 60)
        goal.runningSince = .infinity
        #expect(!goal.isValid)
    }

    @Test(arguments: [(812, "812 tokens"), (1_000, "1k tokens"), (71_400, "71k tokens"), (999_999, "999k tokens"),
                      (1_000_000, "1M tokens"), (1_640_000, "1.6M tokens"), (47_049_812, "47M tokens")])
    func tokenCountsReadInThousandsThenMillions(tokens: Int, expected: String) {
        #expect(NativeGoal(id: Self.id, text: "Tests pass", state: .working, tokensUsed: tokens).metaLabel == expected)
    }

    @Test func confirmationAndModelDisclosureRoundTripWithSafeNotificationMetadata() throws {
        var goal = NativeGoal(id: Self.id, text: "SECRET goal text", state: .needsYou, tokensUsed: 3000,
                              reason: "SECRET checker reason", evidence: "SECRET tool quote", summary: "SECRET summary",
                              checkedBy: "provider/thread-model", confirmationRequired: true, checkCount: 25)
        #expect(goal.isValid)
        #expect(try Wire.roundTrip(goal) == goal)
        #expect(!goal.notificationLabel.contains("SECRET"))
        goal.state = .met
        #expect(!goal.isValid)
        goal.confirmationRequired = false; goal.confirmedByUser = true
        #expect(goal.isValid)
        #expect(try Wire.roundTrip(goal) == goal)
        #expect(goal.notificationLabel == "3k tokens · confirmed by you")
        #expect(goal.metaLabel == "3k tokens", "the separate attestation line avoids repeating confirmation in metadata")
        goal.confirmedByUser = false
        #expect(goal.notificationLabel == "3k tokens · goal met")
        goal.checkedBy = "model\nSECRET tool quote"
        #expect(!goal.isValid)
        goal.checkedBy = "model\u{7f}"
        #expect(!goal.isValid)
        goal.checkedBy = String(repeating: "x", count: 257)
        #expect(!goal.isValid)
    }

    @Test func reasonBoundsMatchTheControllerAt4096UTF16Units() {
        var goal = NativeGoal(id: Self.id, text: "Tests pass", state: .needsYou, reason: String(repeating: "x", count: 4096))
        #expect(goal.isValid)
        goal.reason! += "x"
        #expect(!goal.isValid)
        goal.reason = String(repeating: "😀", count: 2048)
        #expect(goal.isValid)
        goal.reason! += "😀"
        #expect(!goal.isValid)
    }

    @Test func oldSnapshotsHaveNoGoalAndNewSnapshotsKeepIt() throws {
        var snapshot = try NativeThreadWireTests.snapshot(adding: [:])
        #expect(snapshot.goal == nil)
        snapshot.goal = NativeGoal(id: Self.id, text: "tests pass", state: .paused)
        #expect(try Wire.roundTrip(snapshot).goal == snapshot.goal)
        let met = NativeGoal(id: Self.id, text: "tests pass", state: .met)
        #expect(met.metaLabel == "0 tokens")
    }
}
