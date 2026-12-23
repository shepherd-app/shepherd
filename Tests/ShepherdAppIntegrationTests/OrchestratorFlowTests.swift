import AppKit
import SwiftUI
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdTestSupport
import Testing
@testable import ShepherdApp

/// The Orchestrator page driven through its own controls (Shepherd · Orchestrators): the production `OrchestratorPage` in an
/// offscreen window, a real `OrchestratorsModel` and `OrchestratorClient`, and a scripted host behind the client's transport.
/// Controls are pressed through accessibility, as VoiceOver does. An offscreen window has no key focus, keyboard or paste, so the
/// composer's text is set on the client (what typing does) and Send is pressed; nothing here posts input to a window.
/// Each scenario runs in its own process (`AccessibilityNode.enable()`), on scratch paths, with fictional names.
@Suite("Orchestrator flow", .integrationTimeLimit)
struct OrchestratorFlowTests {
    private struct LeadWindow: View {
        let vm: ShepherdViewModel
        let model: OrchestratorsModel

        var body: some View {
            HStack {
                OrchestratorSidebarSection(vm: vm).frame(width: 230)
                if vm.shownDestination == .project {
                    OrchestratorPage(model: model, chrome: PageHeaderChrome())
                }
            }
        }
    }

    @Test func sidebarCreatesARealLeadAndAcceptsTheWorkersEvidence() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) {
            await completingScenario { @MainActor in
                AccessibilityNode.enable()
                try StubPi.installAsEngine()
                let app = try AppHarness(orchestrators: true)
                defer { app.stop() }
                app.scratch.useRealPeerCheck()
                let folder = app.dir.appendingPathComponent("Atlas")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let space = Space(name: "Atlas", path: folder.path)
                let vm = try await app.start(with: ShepherdState(spaces: [space]))
                let model = try #require(vm.orchestrators)
                let client = model.client
                let window = OffscreenWindow(size: CGSize(width: 1460, height: 900), dark: false,
                    LeadWindow(vm: vm, model: model))
                defer { window.close() }
                try window.press("New Orchestrator")
                try await eventuallyOnMain("new blank thread") {
                    client.selected != nil && window.controls().contains { $0.label == "Send" }
                }
                #expect(client.leads.isEmpty && client.draft.isEmpty)
                @MainActor func send(_ text: String) async throws {
                    client.draft = text
                    try await eventuallyOnMain("enabled send") { window.controls().contains { $0.label == "Send" && $0.isEnabled } }
                    try window.press("Send")
                }
                try await send("fixture-delegate:\(space.id.rawValue)")
                try await eventuallyOnMain("reviewed replay in the Work pane") {
                    window.controls().contains { $0.label == "Replay, Rowan, verified" }
                }
                try window.press("Replay, Rowan, verified")
                try await eventuallyOnMain("exact worker and lead evidence") {
                    client.inspection?.entries.filter { $0.kind == .evidence }.map(\.text) ==
                        ["Replay check: one alert.", "Confirmed a single alert on replay."]
                }
                try window.press("Back to work")
                try await send("Stop")
                try await eventuallyOnMain("team stop") { client.thread?.leads.first?.stopped == true }
                try await send("Resume")
                try await eventuallyOnMain("team resume") { client.thread?.leads.first?.stopped == false }
                #expect(client.thread?.assignments.count == 1)
                #expect(client.leads.count == 1)
                #expect(app.server.state.agents.isEmpty)
            }
        }
        expectScenarioCompleted(result)
    }

    /// Pressing the evidence in the conversation opens that assignment's own record beside it; Back, Hide and Show keep the
    /// place and the unsent draft, and opening evidence sends nothing to the lead.
    @Test func evidenceOpensItsRecordAndHidingShowingAndBackKeepTheConversation() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) {
            await completingScenario { try await Self.openEvidence() }
        }
        expectScenarioCompleted(result)
    }

    @Test func evidenceOnAnOlderPageStillOpensItsOwnRecord() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) {
            await completingScenario { @MainActor in
                let host = OrchestratorFixtureHost.atlas()
                host.earlierEvidence = .init(kind: .evidence, text: "Earlier replay result", assignmentID: host.replay.id,
                                             attemptID: host.replay.attemptID)
                let rig = try await Rig(host: host, selecting: host.leadID)
                defer { rig.stop() }
                let store = rig.client.threadStore(for: host.leadID)
                try await eventuallyOnMain("native history is ready") { store.ready }
                await store.loadOlder()
                await rig.client.refresh()
                try await eventuallyOnMain("the paged evidence card") { rig.labels().contains { $0.contains("Earlier replay result") } }
                try rig.press(try #require(rig.labels().first { $0.contains("Earlier replay result") }))
                try await eventuallyOnMain("the original assignment opens") {
                    rig.client.inspecting == host.replay.id && rig.shows("Full log: eleven-second replay")
                }
                #expect(host.sent.isEmpty)
            }
        }
        expectScenarioCompleted(result)
    }

    @Test func partialMarkdownRendersBeforeSettlementAndBecomesOneNativeReply() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) {
            await completingScenario { @MainActor in
                let host = OrchestratorFixtureHost.atlas()
                let rig = try await Rig(host: host, selecting: host.leadID)
                defer { rig.stop() }
                let store = rig.client.threadStore(for: host.leadID)
                let partial = OrchestratorEntry(kind: .lead, text: "Checking **delivery IDs**.")
                host.stream = .init(lead: host.leadID, entry: partial, sequence: 1)
                await rig.client.refresh()
                try await eventuallyOnMain("visible Markdown before the host saves a reply") {
                    rig.shows("delivery IDs") && store.snapshot?.provisional.first?.entryID == partial.id.uuidString
                }
                let reply = OrchestratorEntry(id: partial.id, kind: .lead,
                    text: partial.text + "\n\n```swift\nlet deliveries = 1\n```\n\nOne alert fired.", date: partial.date)
                host.stream = .init(lead: host.leadID, entry: reply, sequence: 2)
                await rig.client.refresh()
                // The Copy button is hover-only. Inspect the actual native field as ThreadCodeBlockTests does.
                @MainActor func selectableCode(in view: NSView) -> Bool {
                    if let field = view as? NSTextField, field.isSelectable, !field.isEditable,
                       field.stringValue.trimmingCharacters(in: .newlines) == "let deliveries = 1" { return true }
                    return view.subviews.contains { selectableCode(in: $0) }
                }
                try await eventuallyOnMain("the new words in the live reply") { rig.shows("One alert fired.") }
                try await eventuallyOnMain("a live, selectable native code block") {
                    selectableCode(in: rig.window.host)
                }
                host.settle(reply)
                await rig.client.refresh()
                try await eventuallyOnMain("the persisted reply and no provisional duplicate") {
                    store.snapshot?.provisional.isEmpty == true &&
                    store.snapshot?.messages.filter { $0.entryID == reply.id.uuidString }.count == 1 &&
                    rig.shows("One alert fired.") && selectableCode(in: rig.window.host)
                }
            }
        }
        expectScenarioCompleted(result)
    }

    /// The Work pane's folds, search, tabs and rows, and a row with nothing recorded says so.
    @Test func workPaneFoldsSearchesAndOpensRows() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) {
            await completingScenario { try await Self.workPane() }
        }
        expectScenarioCompleted(result)
    }

    /// A message that can't be delivered keeps its draft and its operation ID: Try again and Send are safe to repeat, the retry
    /// is the same message, and the next message is a new one.
    @Test func aFailedSendKeepsTheDraftAndRecoversWithoutSendingTwice() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) {
            await completingScenario { try await Self.failAndRecover() }
        }
        expectScenarioCompleted(result)
    }

    /// New Orchestrator is blank until its first message; each lead keeps its own unsent text while another is open.
    @Test func aNewLeadStartsWithItsFirstMessageAndLeadsKeepTheirOwnDrafts() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) {
            await completingScenario { try await Self.newLeadAndDrafts() }
        }
        expectScenarioCompleted(result)
    }

    /// "stop" is admitted while an earlier message is still being delivered; an ordinary message waits behind it. Stopped work
    /// shows as stopped, and the held message still lands afterwards.
    @Test func stopIsNotHeldBehindAMessageInFlight() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) {
            await completingScenario { try await Self.stopWhileSending() }
        }
        expectScenarioCompleted(result)
    }

    /// The lead's composer is the one every thread has: attach, image-only send, the host's model picker with reasoning, and a
    /// pick that reaches this lead's next message alone. A text-only model takes the attach control away.
    @Test func theComposerIsTheThreadComposerWithImagesAndModelControls() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) {
            await completingScenario { try await Self.fullComposer() }
        }
        expectScenarioCompleted(result)
    }

    /// Each lead keeps its own words and images while another is open, and a send accepted late clears only its own lead.
    @Test func leadsKeepTheirOwnAttachmentsAndALateAcceptanceReachesNoOtherLead() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) {
            await completingScenario { try await Self.perLeadInput() }
        }
        expectScenarioCompleted(result)
    }

    /// An older host takes words only: the same composer, with no attach control and no model chip that would not reach it.
    @Test func anOlderHostKeepsTheComposerTextOnly() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) {
            await completingScenario { try await Self.textOnly() }
        }
        expectScenarioCompleted(result)
    }

    // MARK: Scenarios

    private static let catalog = ModelListing(
        models: ["anthropic/claude-sonnet-4-5", "openai/gpt-5", "acme/text-only"], defaultModel: "anthropic/claude-sonnet-4-5",
        serviceTiers: ["openai/gpt-5": ["standard", "fast"]], withoutImages: ["acme/text-only"])

    private static func png() -> ImageAttachment {
        ImageAttachment(name: "shot.png", image: NativeImage(mimeType: "image/png", data: Data([1, 2, 3])))
    }

    @MainActor
    private static func fullComposer() async throws {
        let host = OrchestratorFixtureHost.atlas()
        let rig = try await Rig(host: host, selecting: host.leadID, catalog: catalog)
        defer { rig.stop() }
        let lead = host.leadID
        func chip() -> Control? { rig.window.controls().first { $0.label?.hasPrefix("Model settings:") == true } }
        try await eventuallyOnMain("the thread composer's controls") {
            rig.window.layout()
            return chip()?.label == "Model settings: anthropic/claude-sonnet-4-5" && rig.control("Attach file") != nil
        }
        #expect(rig.control("Send") == nil && rig.control("Stop")?.isEnabled == true, "the working lead offers Stop instead of an empty send")
        #expect(rig.control("Starting the agent") == nil && rig.control("Waiting for the agent") == nil, "no agent is starting")

        // An image alone is a message.
        let input = rig.model.input(for: lead)
        input.attachments.add([("shot.png", png())])
        try await rig.waitForControl("Send")
        try rig.press("Send")
        try await eventuallyOnMain("the image-only message at the lead") { host.sent.count == 1 }
        #expect(host.sent[0].lead == lead && host.sent[0].text.isEmpty && host.sent[0].images == 1 && host.sent[0].model == nil)
        try await eventuallyOnMain("the image-only message reaches the native thread") {
            rig.client.composerStore(for: lead).snapshot?.messages.last(where: { $0.role == "user" })?.blocks.map(\.kind) == [.text, .unsupportedImage]
        }
        try await eventuallyOnMain("the image to leave the composer and show as sent") {
            rig.window.layout()
            return input.attachments.isEmpty && rig.shows("1 image")
        }

        // The host's own picker, with reasoning, applies to this lead's next message.
        try rig.press("Model settings: anthropic/claude-sonnet-4-5")
        try await eventuallyOnMain("the settings popover") { rig.window.layout(); return rig.window.element("Model, thinking and speed") != nil }
        let pick = "openai/gpt-5"
        func listed(_ control: Control) -> Bool { control.label == pick || control.label?.hasPrefix(pick + ", ") == true }
        try await eventuallyOnMain("the host's models") {
            rig.window.layout(); return rig.window.controls().contains { listed($0) && $0.isEnabled }
        }
        try rig.press(try #require(rig.window.controls().first(where: listed)?.label))
        try await eventuallyOnMain("the pick") { rig.window.layout(); return rig.client.composerModel == pick && chip()?.label == "Model settings: \(pick)" }
        #expect(host.sent.count == 1, "choosing sends nothing and changes no engineer")
        try rig.press("Model settings: \(pick)")
        try await eventuallyOnMain("the Thinking segments") { rig.window.layout(); return !rig.window.buttons(in: "Thinking").isEmpty }
        try rig.window.press("High", in: "Thinking")
        try await eventuallyOnMain("the level") { rig.client.composerThinking == "high" }
        try await rig.send("Use the larger model for this")
        try await eventuallyOnMain("the message with its settings") { host.sent.count == 2 }
        #expect(host.sent[1].model == pick && host.sent[1].thinking == "high" && host.sent[1].images == 0)
        #expect(host.sent[1].tier == .standard, "a chosen model names its speed")

        // Speed is the same settings: the Speed menu is offered for this model and its pick rides the next message.
        try await eventuallyOnMain("Speed to be offered") {
            rig.window.layout(); return rig.client.offeredServiceTiers == [.standard, .fast]
        }
        // Choosing a level leaves the normal thread popover open. A native click outside
        // dismisses it, but an accessibility press on Send need not do so.
        rig.window.layout()
        if rig.window.element("Model, thinking and speed") == nil { try rig.press("Model settings: \(pick)") }
        try await eventuallyOnMain("the Fast switch") {
            rig.window.layout()
            return ControlPress.controls(in: "Speed", under: rig.window.host).first?.label == "Fast"
        }
        try rig.window.press("Fast", in: "Speed")
        try await eventuallyOnMain("the tier") { rig.client.composerServiceTier == .fast }
        #expect(host.sent.count == 2, "choosing speed sends nothing")
        try await rig.send("Now faster")
        try await eventuallyOnMain("the fast message") { host.sent.count == 3 }
        #expect(host.sent[2].tier == .fast && host.sent[2].model == pick && host.sent[2].thinking == "high")
        try await eventuallyOnMain("the host to keep them") { rig.client.leads.first?.model == pick && rig.client.composerModel == pick }

        // A model that takes no images leaves no way to attach one.
        _ = rig.client.chooseModel("acme/text-only", thinking: nil)
        try await eventuallyOnMain("attach to go") { rig.window.layout(); return rig.control("Attach file") == nil }
        #expect(!rig.client.acceptsImages)
        try await rig.waitForControl("Stop")
        try rig.press("Stop")
        try await eventuallyOnMain("the team stops and Send returns") {
            rig.window.layout()
            return host.sent.last?.text == "stop" && rig.client.leads.first?.stopped == true
                && rig.control("Send")?.isEnabled == false && rig.control("Stop") == nil
        }
    }

    @MainActor
    private static func perLeadInput() async throws {
        let host = OrchestratorFixtureHost.atlas()
        let rig = try await Rig(host: host, selecting: host.leadID, catalog: catalog)
        defer { rig.stop() }
        let atlas = host.leadID
        try await rig.waitForControl("Attach file")
        rig.model.input(for: atlas).attachments.add([("shot.png", png())])
        rig.client.draft = "Look at this"
        try await rig.waitForControl("Send")

        // Another lead starts empty and keeps its own words.
        rig.model.newLead()
        let fresh = try #require(rig.client.selected)
        try await eventuallyOnMain("the other lead's empty composer") {
            rig.window.layout(); return rig.control("Send")?.isEnabled == false && rig.control("Attach file") != nil
        }
        #expect(rig.client.draft.isEmpty && rig.model.input(for: fresh).attachments.isEmpty)
        rig.client.draft = "Plan the release"
        rig.model.select(atlas)
        try await rig.waitForControl("Send")
        #expect(rig.client.draft == "Look at this" && rig.model.input(for: atlas).attachments.images.count == 1)

        // Send to Atlas, then leave while the host holds the reply: the late acceptance clears Atlas only.
        let held = Gate()
        host.hold = held
        try rig.press("Send")
        try await eventuallyOnMain("the message at the host") { host.sent.count == 1 }
        rig.model.select(fresh)
        #expect(rig.client.draft == "Plan the release")
        held.open()
        try await eventuallyOnMain("the acceptance") { host.entries(atlas).contains { $0.imageCount == 1 } }
        try await eventuallyOnMain("Atlas's composer to be cleared") { rig.model.input(for: atlas).attachments.isEmpty }
        #expect(rig.client.draft == "Plan the release" && rig.client.selected == fresh, "the open lead's words stay")
        #expect(host.sent.map(\.lead) == [atlas] && host.sent[0].images == 1, "nothing went to the other lead")
        rig.model.select(atlas)
        #expect(rig.client.draft.isEmpty)
    }

    @MainActor
    private static func textOnly() async throws {
        let host = OrchestratorFixtureHost.atlas()
        let rig = try await Rig(host: host, selecting: host.leadID)
        defer { rig.stop() }
        try await eventuallyOnMain("the composer") { rig.window.layout(); return rig.control("Send") != nil }
        #expect(!rig.client.supportsComposer)
        #expect(rig.control("Attach file") == nil, "no attach where the host takes no images")
        #expect(!rig.labels().contains { $0.hasPrefix("Model settings:") }, "no model chip that would reach nothing")
        try await rig.send("Words only")
        try await eventuallyOnMain("a plain message") { host.sent.map(\.text) == ["Words only"] }
        #expect(host.requests.contains { if case .message = $0 { true } else { false } })
        #expect(!host.requests.contains { if case .compose = $0 { true } else { false } })
    }

    @MainActor
    private static func openEvidence() async throws {
        let host = OrchestratorFixtureHost.atlas()
        let rig = try await Rig(host: host, selecting: host.leadID)
        defer { rig.stop() }
        let replayRow = "Ignore replayed notifications, Rowan, reported"
        try await rig.waitForControl(replayRow)
        #expect(rig.control("Send")?.isEnabled == false, "an empty draft sends nothing")

        rig.client.draft = "Ask Kai whether iPhone matches"
        let card = try #require(rig.labels().first { $0.contains("eleven-second replay confirmed") },
                                "the evidence card is a control: \(rig.labels())")
        try rig.press(card)
        #expect(rig.client.inspecting == host.replay.id)
        let leadStore = rig.client.threadStore(for: host.leadID)
        let engineerStore = rig.client.threadStore(for: host.leadID, assignmentID: host.replay.id)
        try await eventuallyOnMain("two native thread views to load distinct histories without a manual refresh") {
            leadStore.ready && engineerStore.ready && !leadStore.listRows.isEmpty && !engineerStore.listRows.isEmpty
        }
        #expect(leadStore !== engineerStore)
        #expect(host.requests.contains(.history(host.leadID, assignmentID: host.replay.id, before: nil)))
        try await rig.waitForControl("Back to work")
        do {
            try await eventuallyOnMain("the evidence itself, not a restatement", timeout: .seconds(5)) { rig.shows("Full log: eleven-second replay") }
        } catch {
            Issue.record("Evidence nodes: \(rig.window.elements().compactMap { $0.label ?? $0.value }.suffix(28)); entries: \(rig.client.inspection?.entries.count ?? -1)")
            throw error
        }
        let editors = rig.window.elements().filter { $0.role == "AXTextArea" || $0.role == "AXTextField" }
        #expect(editors.count == 1, "evidence is read-only; only the lead composer accepts text")
        #expect(editors.first?.value == rig.client.draft)
        #expect(rig.labels().filter { $0 == "Send" }.count == 1)
        #expect(host.sent.isEmpty, "opening evidence sends nothing to the lead")
        #expect(rig.client.draft == "Ask Kai whether iPhone matches")

        // Hide and show the inspector: the open record and the draft stay.
        try rig.press("Hide work")
        #expect(!rig.model.paneOpen)
        try await rig.waitForControl("Show work")
        try rig.press("Show work")
        #expect(rig.model.paneOpen)
        try await rig.waitForControl("Hide work")
        try await rig.waitForControl("Back to work")
        #expect(rig.client.inspecting == host.replay.id)
        #expect(rig.client.draft == "Ask Kai whether iPhone matches")

        // The pane's own Close hides it too.
        try rig.press("Close")
        #expect(!rig.model.paneOpen)
        try await rig.waitForControl("Show work")
        try rig.press("Show work")
        try await rig.waitForControl("Back to work")

        // Back returns to the list of work.
        try rig.press("Back to work")
        #expect(rig.client.inspecting == nil && rig.client.inspection == nil)
        try await rig.waitForControl(replayRow)
        #expect(rig.client.draft == "Ask Kai whether iPhone matches")
        #expect(host.sent.isEmpty)

        // A row opens the same inspector as the transcript does.
        try rig.press(replayRow)
        #expect(rig.client.inspecting == host.replay.id)
        try rig.press("Back to work")
        #expect(rig.client.inspecting == nil)
    }

    @MainActor
    private static func workPane() async throws {
        let host = OrchestratorFixtureHost.atlas()
        host.scheduler = true
        let rig = try await Rig(host: host, selecting: host.leadID)
        defer { rig.stop() }
        let replayRow = "Ignore replayed notifications, Rowan, reported"
        let testRow = "Test reconnecting on iPhone, Kai, working"
        let reviewRow = "Review with Opus, Mira, waiting"
        try await rig.waitForControl(reviewRow)
        #expect(rig.control(replayRow) != nil && rig.control(testRow) != nil)

        try await rig.waitForControl("Dispatch eligible")
        try rig.press("Dispatch eligible")
        try await eventuallyOnMain("dispatch of the current lead's queue without changing the pin") {
            host.requests.contains {
                if case .schedule(host.leadID, _, 4, .dispatch) = $0 { return true }
                return false
            } && !rig.client.loading
        }
        #expect(rig.control(reviewRow) != nil)
        if let path = ProcessInfo.processInfo.environment["SHEPHERD_PREVIEW_DIR"] {
            for dark in [false, true] {
                let shot = OffscreenWindow(size: CGSize(width: 1440, height: 900), dark: dark,
                                           OrchestratorPage(model: rig.model, chrome: PageHeaderChrome()))
                defer { shot.close() }
                shot.layout()
                let view = shot.host
                let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                let png = try #require(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: path).appendingPathComponent("schedule-\(dark ? "dark" : "light").png"))
            }
        }

        // Folding a group hides its rows and keeps the others; unfolding brings them back.
        try rig.press("Waiting, 1 assignments, open")
        #expect(rig.model.folded == [.status(.waiting)])
        try await eventuallyOnMain("the folded row to leave") { rig.control(reviewRow) == nil && rig.control(replayRow) != nil }
        try rig.press("Waiting, 1 assignments, folded")
        #expect(rig.model.folded.isEmpty)
        try await rig.waitForControl(reviewRow)

        // Search narrows the list to what matches.
        rig.model.query = "kai"
        try await eventuallyOnMain("the search to narrow the list") {
            rig.control(testRow) != nil && rig.control(replayRow) == nil && rig.control(reviewRow) == nil
        }
        rig.model.query = "nothing like this"
        try await eventuallyOnMain("no matches") { rig.shows("No work matches.") }
        rig.model.query = ""
        try await rig.waitForControl(replayRow)

        // Files and Usage are this lead's own lists; Work returns.
        try rig.press("Files")
        try await eventuallyOnMain("the empty Files list") { rig.shows("No file edits recorded.") }
        try rig.press("Usage")
        try await eventuallyOnMain("the empty Usage list") { rig.shows("No token counts reported.") }
        try rig.press("Work")
        try await rig.waitForControl(reviewRow)

        // Work with nothing recorded says so, and Back is there.
        try rig.press(reviewRow)
        #expect(rig.client.inspecting == host.review.id)
        try await eventuallyOnMain("the scheduled row loads its record without a manual refresh") {
            host.requests.contains(.history(host.leadID, assignmentID: host.review.id, before: nil))
                && rig.shows("Nothing recorded for this work yet.")
        }
        try rig.press("Back to work")
        try await rig.waitForControl(reviewRow)
        #expect(host.sent.isEmpty)
    }

    @MainActor
    private static func failAndRecover() async throws {
        let host = OrchestratorFixtureHost.atlas()
        let rig = try await Rig(host: host, selecting: host.leadID)
        defer { rig.stop() }
        let text = "Please confirm the iPhone result"
        let before = rig.client.thread?.entries.count
        #expect(before != nil && before != 0)

        host.down = true
        try await rig.send(text)
        try await eventuallyOnMain("the failure to show") { rig.client.error == "Host unreachable" && !rig.client.loading }
        try await rig.waitForControl("Try again")
        #expect(rig.client.draft == text, "a message that did not arrive stays in the composer")
        #expect(rig.client.thread?.entries.count == before, "nothing is shown as sent")

        // Try again while the host is still down: the banner stays and so does the draft.
        let asked = host.requests.count
        try rig.press("Try again")
        try await eventuallyOnMain("the retry to reach the host") { host.requests.count > asked && !rig.client.loading }
        #expect(rig.client.error == "Host unreachable" && rig.client.draft == text)

        // Sending the same text again is the same message, not a second one.
        try await rig.send(text)
        try await eventuallyOnMain("the second failure") { host.sent.count == 2 && !rig.client.loading }
        #expect(Set(host.sent.map(\.operation)).count == 1, "a retry reuses the operation ID")
        #expect(rig.client.draft == text)

        // The host is back: Try again clears the banner and leaves the draft for Send.
        host.down = false
        try rig.press("Try again")
        try await eventuallyOnMain("the banner to clear") { rig.client.error == nil && rig.control("Try again") == nil }
        #expect(rig.client.draft == text && host.sent.count == 2)

        try rig.press("Send")
        try await eventuallyOnMain("the message to land and the composer to empty") {
            rig.client.draft.isEmpty && rig.client.thread?.entries.contains { $0.kind == .person && $0.text == text } == true
        }
        #expect(host.sent.count == 3 && Set(host.sent.map(\.operation)).count == 1)
        #expect(Set(host.sent.map(\.revision)).count == 1, "every try named the revision it read")
        #expect(host.entries(host.leadID).filter { $0.text == text }.count == 1, "the host kept it once")

        // The next message is a new one at the revision the first one reached.
        try await rig.send("Thanks")
        try await eventuallyOnMain("the next message to land") { host.sent.count == 4 && rig.client.draft.isEmpty }
        #expect(host.sent[3].operation != host.sent[0].operation && host.sent[3].revision > host.sent[0].revision)
    }

    @MainActor
    private static func newLeadAndDrafts() async throws {
        let host = OrchestratorFixtureHost.atlas()
        let rig = try await Rig(host: host, selecting: host.leadID)
        defer { rig.stop() }
        let atlas = host.leadID

        rig.model.newLead()
        let fresh = try #require(rig.client.selected)
        #expect(fresh != atlas && rig.client.thread == nil && rig.client.draft.isEmpty)
        #expect(host.leadSummaries.count == 1, "a blank conversation is not on the host")
        try await eventuallyOnMain("the blank conversation to show") { rig.shows("Say what you want done.") }

        try await rig.send("Plan the weekend release")
        try await eventuallyOnMain("the lead to exist with its first exchange") {
            host.leadSummaries.contains { $0.id == fresh } && rig.client.leads.contains { $0.id == fresh }
                && rig.client.thread?.entries.count == 2
        }
        #expect(host.sent.first?.lead == fresh && host.sent.first?.revision == 0)
        #expect(rig.client.draft.isEmpty)

        // Each lead keeps its own unsent text while another is open.
        rig.client.draft = "unfinished thought"
        rig.model.select(atlas)
        #expect(rig.client.draft.isEmpty)
        rig.client.draft = "for Atlas"
        rig.model.select(fresh)
        #expect(rig.client.draft == "unfinished thought")
        rig.model.select(atlas)
        #expect(rig.client.draft == "for Atlas")
        await rig.client.refresh()
        #expect(rig.client.thread?.leads.first?.id == atlas)
        try await rig.waitForControl("Ignore replayed notifications, Rowan, reported")
        #expect(host.sent.count == 1, "switching sends nothing")
    }

    @MainActor
    private static func stopWhileSending() async throws {
        let host = OrchestratorFixtureHost.atlas()
        let rig = try await Rig(host: host, selecting: host.leadID)
        defer { rig.stop() }
        let running = "Test reconnecting on iPhone, Kai, working"
        try await rig.waitForControl(running)

        let held = Gate()
        host.hold = held
        try await rig.send("Look into the delay")
        try await eventuallyOnMain("the first message to reach the host") { host.sent.count == 1 }

        // An ordinary message waits behind the one in flight: it is not sent, and its text stays.
        try await rig.send("Also check Mira's review")
        #expect(rig.client.draft == "Also check Mira's review")

        // Stop is not held behind it.
        try await rig.send("stop")
        do {
            try await eventuallyOnMain("the stop to reach the host and the work to show stopped", timeout: .seconds(5)) {
                host.sent.map(\.text) == ["Look into the delay", "stop"] && rig.client.leads.first?.stopped == true
                    && rig.control("Test reconnecting on iPhone, Kai, stopped") != nil
            }
        } catch {
            Issue.record("Stop state: \(host.sent.map(\.text)), \(rig.labels()), \(rig.client.leads.first?.stopped == true)")
            throw error
        }
        #expect(rig.control(running) == nil)
        #expect(!host.entries(host.leadID).contains { $0.text == "Look into the delay" }, "the held message has not landed")

        // A late success must not clear a newer unsent draft or undo the stop.
        rig.client.draft = "Ask me before restarting"
        held.open()
        try await eventuallyOnMain("the held message to land") {
            rig.client.thread?.entries.contains { $0.kind == .person && $0.text == "Look into the delay" } == true
        }
        #expect(rig.client.draft == "Ask me before restarting")
        #expect(rig.client.leads.first?.stopped == true && rig.client.error == nil)
    }
}

// MARK: Rig

/// The production page over a real model and client, in an offscreen window on a scratch app.
@MainActor
private final class Rig {
    let app: AppHarness
    let host: OrchestratorFixtureHost
    let model: OrchestratorsModel
    let window: OffscreenWindow
    var client: OrchestratorClient { model.client }

    init(host: OrchestratorFixtureHost, selecting lead: OrchestratorID, catalog: ModelListing? = nil) async throws {
        AccessibilityNode.enable()
        let app = try AppHarness()
        _ = try await app.start()
        let connection = try #require(try app.remoteHosts.thisMacHost(), "this Mac's host connection")
        let client = OrchestratorClient(transport: { try await host.transport($0) }, catalog: catalog)
        client.select(lead)
        await client.refresh()
        let model = OrchestratorsModel(client: client, host: connection)
        self.host = host
        self.app = app
        self.model = model
        window = OffscreenWindow(size: CGSize(width: 1440, height: 900), dark: true,
                                 OrchestratorPage(model: model, chrome: PageHeaderChrome()))
    }

    func stop() {
        model.disappear()
        window.close()
        app.stop()
    }

    func labels() -> [String] { window.controls().compactMap(\.label) }

    func control(_ label: String) -> Control? { window.controls().first { $0.label == label } }

    /// Text drawn on the page (not only controls).
    func shows(_ text: String) -> Bool {
        window.elements().contains { ($0.label ?? "").contains(text) || ($0.value ?? "").contains(text) }
    }

    func waitForControl(_ label: String, enabled: Bool = true) async throws {
        try await eventuallyOnMain("the \"\(label)\" control") {
            window.controls().contains { $0.label == label && $0.isEnabled == enabled }
        }
    }

    @discardableResult
    func press(_ label: String) throws -> Control { try window.press(label) }

    /// What typing does, then a press of Send: an offscreen window takes no keyboard or paste.
    func send(_ text: String) async throws {
        client.draft = text
        try await waitForControl("Send")
        try press("Send")
    }
}

// MARK: Scripted host

/// A scripted Orchestrator host: one team, a lead's transcript, per-assignment records, and the failures a real host has.
@MainActor
private final class OrchestratorFixtureHost {
    struct Down: LocalizedError { var errorDescription: String? { "Host unreachable" } }
    struct Sent: Equatable {
        let lead: OrchestratorID; let operation: UUID; let revision: Int; let text: String
        var images = 0
        var model: String?
        var thinking: String?
        var tier: ServiceTier?
    }

    private(set) var requests: [OrchestratorRequest] = []
    private(set) var sent: [Sent] = []
    /// Every request fails, as an unreachable host does.
    var down = false
    var scheduler = false
    /// An ordinary message waits here before the host takes it.
    var hold: Gate?

    let leadID: OrchestratorID
    private(set) var leadSummaries: [OrchestratorSummary]
    private var transcripts: [OrchestratorID: [OrchestratorEntry]] = [:]
    var stream: OrchestratorStream?
    var earlierEvidence: OrchestratorEntry?

    func settle(_ reply: OrchestratorEntry) {
        transcripts[leadID, default: []].append(reply)
        stream = nil
        leadSummaries[0].revision += 1
    }
    private var records: [AssignmentID: [OrchestratorEntry]] = [:]
    private var accepted: Set<UUID> = []
    private var assignments: [OrchestratorAssignment]
    private let engineers: [OrchestratorEngineer]
    private let initiatives: [OrchestratorInitiative]
    private var tick = 0

    let replay: OrchestratorAssignment
    let review: OrchestratorAssignment

    func entries(_ lead: OrchestratorID) -> [OrchestratorEntry] { transcripts[lead] ?? [] }

    private func stamp() -> Date {
        tick += 1
        return Date(timeIntervalSince1970: 1_700_000_000 + Double(tick))
    }

    /// "Atlas delivery": Rowan's reported replay test with its evidence, Kai running, Mira waiting for a model that isn't there.
    static func atlas() -> OrchestratorFixtureHost { OrchestratorFixtureHost() }

    private init() {
        let rowan = OrchestratorEngineer(name: "Rowan", expertise: "Notification delivery")
        let kai = OrchestratorEngineer(name: "Kai", expertise: "Regression testing")
        let mira = OrchestratorEngineer(name: "Mira", expertise: "Review")
        let group = OrchestratorInitiative(title: "Notifications")
        let space = SpaceID()
        let replay = OrchestratorAssignment(engineerID: rowan.id, initiativeID: group.id, spaceID: space,
                                            title: "Ignore replayed notifications", phase: .reported, detail: "Ready for review")
        let test = OrchestratorAssignment(engineerID: kai.id, initiativeID: group.id, spaceID: space,
                                          title: "Test reconnecting on iPhone", phase: .running, detail: "Checking delayed deliveries")
        let review = OrchestratorAssignment(engineerID: mira.id, initiativeID: group.id, spaceID: space,
                                            title: "Review with Opus", phase: .waiting, detail: "Waiting for the requested model")
        self.replay = replay
        self.review = review
        engineers = [rowan, kai, mira]
        initiatives = [group]
        assignments = [replay, test, review]
        let lead = OrchestratorSummary(name: "Atlas delivery", revision: 4, working: 1)
        leadID = lead.id
        leadSummaries = [lead]
        transcripts[lead.id] = [
            OrchestratorEntry(kind: .person, text: "Why was the two-second delay rejected?", date: stamp()),
            OrchestratorEntry(kind: .lead, text: "Rowan found November's test. Replaying the last delivery took eleven seconds.", date: stamp()),
            OrchestratorEntry(kind: .evidence, text: "ReplayTests: eleven-second replay confirmed",
                              assignmentID: replay.id, attemptID: replay.attemptID, date: stamp()),
            OrchestratorEntry(kind: .progress, text: test.detail, assignmentID: test.id, attemptID: test.attemptID, date: stamp())
        ]
        records[replay.id] = [
            OrchestratorEntry(kind: .instruction, text: "Reproduce the replay after a reconnect.", assignmentID: replay.id,
                              attemptID: replay.attemptID, date: stamp()),
            OrchestratorEntry(kind: .evidence,
                              text: "ReplayTests log: the same delivery ID arrived twice and produced one alert. Full log: eleven-second replay.",
                              assignmentID: replay.id, attemptID: replay.attemptID, date: stamp())
        ]
    }

    private static func isStop(_ text: String) -> Bool {
        OrchestratorControl(text, initiatives: [])?.isStop == true
    }

    private func take(lead: OrchestratorID, operation: UUID, text: String, images: Int, model: String?, thinking: String?, tier: ServiceTier?) async -> OrchestratorResult {
        if let hold, !Self.isStop(text) { await hold.wait() }
        guard accepted.insert(operation).inserted else { return OrchestratorResult() }
        if !leadSummaries.contains(where: { $0.id == lead }) {
            leadSummaries.append(OrchestratorSummary(id: lead, name: String(text.prefix(24)), revision: 0))
        }
        let index = leadSummaries.firstIndex { $0.id == lead }!
        leadSummaries[index].revision += 1
        leadSummaries[index].updatedAt = stamp()
        if let model { leadSummaries[index].model = model; leadSummaries[index].thinking = thinking; leadSummaries[index].serviceTier = tier }
        var person = OrchestratorEntry(kind: .person, text: text, date: stamp())
        if images > 0 { person.imageCount = images }
        transcripts[lead, default: []].append(person)
        if Self.isStop(text) {
            leadSummaries[index].stopped = true
            leadSummaries[index].working = 0
            for position in assignments.indices where [.running, .queued, .waiting].contains(assignments[position].phase) {
                assignments[position].phase = .stopped
                assignments[position].detail = "Stopped"
            }
        } else {
            transcripts[lead, default: []].append(OrchestratorEntry(kind: .lead, text: "Understood.", date: stamp()))
        }
        return OrchestratorResult(leads: [leadSummaries[index]])
    }

    func transport(_ request: OrchestratorRequest) async throws -> OrchestratorResult {
        requests.append(request)
        switch request {
        case .message(let lead, let operation, let revision, let text):
            sent.append(Sent(lead: lead, operation: operation, revision: revision, text: text))
        case .compose(let lead, let operation, let revision, let text, let images, let model, let thinking, let tier):
            sent.append(Sent(lead: lead, operation: operation, revision: revision, text: text, images: images.count,
                             model: model, thinking: thinking, tier: tier))
        default: break
        }
        if down { throw Down() }
        switch request {
        case .list:
            return OrchestratorResult(leads: leadSummaries)
        case .read(let id):
            guard let summary = leadSummaries.first(where: { $0.id == id }) else { return OrchestratorResult() }
            let ours = id == leadID
            var result = OrchestratorResult(leads: [summary], engineers: ours ? engineers : [], initiatives: ours ? initiatives : [],
                                            assignments: ours ? assignments : [], entries: transcripts[id] ?? [])
            if ours { result.stream = stream }
            if ours, earlierEvidence != nil { result.before = result.entries.first?.id }
            if ours, scheduler {
                result.schedule = [.init(review, position: 1, blockers: [review.detail])]
            }
            return result
        case .history(leadID, nil, let cursor?) where cursor == transcripts[leadID]?.first?.id:
            return OrchestratorResult(entries: [earlierEvidence].compactMap { $0 })
        case .history(_, let assignment, _):
            return OrchestratorResult(entries: assignment.flatMap { records[$0] } ?? [])
        case .message(let lead, let operation, _, let text):
            return await take(lead: lead, operation: operation, text: text, images: 0, model: nil, thinking: nil, tier: nil)
        case .compose(let lead, let operation, _, let text, let images, let model, let thinking, let tier):
            return await take(lead: lead, operation: operation, text: text, images: images.count, model: model, thinking: thinking, tier: tier)
        case .stop, .resume, .schedule:
            return OrchestratorResult()
        }
    }
}
