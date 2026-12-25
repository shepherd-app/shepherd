import AppKit
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSessions
import ShepherdTestSupport
import ShepherdUI
import Testing
@testable import ShepherdApp

/// The model picker (HarnessPicker boards: the model, Thinking and Speed in one popover), over the real composer in a real window, pressed the way VoiceOver
/// presses: each control is found in the accessibility tree and its press action run
/// (`ControlPress`), and nothing is posted to the window. SwiftUI draws that tree only for a
/// process an assistive client is attached to, which is process-wide, so each scenario runs in
/// its own process.
///
/// Verify full hit areas, not only the drawn bars or label.
@Suite("Model settings popover", .integrationTimeLimit)
struct ModelSettingsPopoverTests {
    @Test func logoRailKeepsSignInAndResetWithTheirOwner() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.pressLogoRail() }
        }
    }

    @MainActor
    static func pressLogoRail() async throws {
        AccessibilityNode.enable()
        let claude = AgentEngine(rawValue: "claude")
        let catalog = HarnessModelPicker(entries: [.init(id: "anthropic/opus"), .init(id: "kestrel:anthropic/opus")],
                                         on: [.init(.pi), .init(claude), .init(.kestrel)])
        let state = HarnessPickerState(catalog, recent: ["kestrel:anthropic/opus"], current: "anthropic/opus")
        var settings: AgentEngine?
        var chosen: [String] = []
        let window = OffscreenWindow(HarnessPicker(
            state: state, thinking: [], currentThinking: nil, speeds: [], currentSpeed: "", resetTitle: "Inherit from the thread",
            choose: { chosen.append($0) }, chooseThinking: { _ in }, chooseSpeed: { _ in },
            openSettings: { settings = $0 }, close: {}))
        defer { window.close() }
        try await eventuallyOnMain("the named Claude Code logo") { window.element("Claude Code") != nil }
        try window.press("Claude Code")
        try await eventuallyOnMain("the harness sign-in action") { window.element("Open Settings ▸ Claude Code") != nil }
        try window.press("Open Settings ▸ Claude Code")
        #expect(settings == claude && chosen.isEmpty)
        try window.press("Recent")
        try await eventuallyOnMain("the recent model with its source") { window.element("anthropic/opus, Kestrel · Anthropic") != nil }
        try window.press("anthropic/opus, Kestrel · Anthropic")
        try window.press("Inherit from the thread")
        #expect(chosen == ["kestrel:anthropic/opus", ""])
        #expect(!window.window.isKeyWindow)
    }

    @Test func fastAndStandardSwitchTheThread() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.switchingSpeed() }
        }
    }

    @Test func pickerStaysLitWhileTheHostCatchesUp() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent]) {
            await completingScenario {
                for dark in [false, true] { try await Self.delayedPicker(dark: dark) }
            }
        }
        expectScenarioCompleted(result)
    }

    @MainActor
    static func delayedPicker(dark: Bool) async throws {
        AccessibilityNode.enable()
        let thread = ComposerThread(dark: dark, speed: true, thinkingLevels: ["off", "minimal", "low", "medium", "high", "xhigh"])
        let reply = Gate()
        thread.thinkingReply = reply
        defer { reply.open(); thread.close() }
        try await thread.waitUntilReady()
        try await openPopover(thread)
        try await thread.settle()
        let window = thread.window
        let track = try #require(window.elements().first { $0.role == "AXGroup" && $0.label == "Thinking" }).frame
        let speed = try #require(ControlPress.controls(in: "Speed", under: window.host).first).frame
        let rows = window.host.convert(window.window.convertFromScreen(track.union(speed)), from: nil).integral
        let initial = FrameTimer.capture(window, rows)
        try window.press("High", in: "Thinking")
        try await eventuallyOnMain("High before any reply") { thread.store.thinking == "high" && thread.store.busy }
        try await thread.settle()
        #expect(FrameTimer.capture(window, rows) != initial)
        try window.press("Fast", in: "Speed")
        try await eventuallyOnMain("Fast before any reply") {
            ControlPress.controls(in: "Speed", under: window.host).first?.value == "Fast"
        }
        try window.press("Fast", in: "Speed")
        try window.press("Medium", in: "Thinking")
        try await thread.settle()
        #expect(thread.store.busy && thread.store.thinking == "medium" && thread.store.serviceTier == .standard)
        #expect(FrameTimer.capture(window, rows) == initial, "Returning to the same choices must restore the same pixels, not disabled rows")
        reply.open()
        var changed = false
        try await eventuallyOnMain("the final choices to reach the host", poll: .milliseconds(1)) {
            window.layout()
            if FrameTimer.capture(window, rows) != initial { changed = true }
            return !thread.store.busy && thread.snapshot.thinking == "medium" && thread.snapshot.serviceTier == "standard"
        }
        #expect(!changed, "An intermediate reply must not flash the old selection")
        try await thread.settle()
        #expect(FrameTimer.capture(window, rows) == initial, "The acknowledgement must not repaint the choices")
    }

    @Test func scrubReleaseKeepsThePreviewUntilTheReply() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent]) {
            await completingScenario {
                try #require(await SyntheticMouse.reachesSwiftUIGestures(), "Off-screen drag delivery unavailable")
                for dark in [false, true] { try await Self.scrubbing(dark: dark) }
            }
        }
        expectScenarioCompleted(result)
    }

    @MainActor
    static func scrubbing(dark: Bool) async throws {
        AccessibilityNode.enable()
        let thread = ComposerThread(dark: dark, speed: true)
        let reply = Gate()
        thread.thinkingReply = reply
        defer { reply.open(); thread.close() }
        try await thread.waitUntilReady()
        try await openPopover(thread)
        try await thread.settle()
        let window = thread.window
        let levels = window.buttons(in: "Thinking")
        let low = window.window.convertFromScreen(try #require(levels.first { $0.label == "Low" }).frame)
        let high = window.window.convertFromScreen(try #require(levels.first { $0.label == "High" }).frame)
        let speed = try #require(ControlPress.controls(in: "Speed", under: window.host).first)
        let end = window.window.convertFromScreen(speed.frame).maxX
        let row = window.host.convert(CGRect(x: low.minX, y: low.minY, width: end - low.minX, height: low.height), from: nil).integral
        let mouse = SyntheticMouse(window: window.window, y: low.midY)
        let initial = FrameTimer.capture(window, row)
        try mouse.press(at: low.midX)
        try mouse.move(to: high.midX)
        try await thread.settle()
        let preview = FrameTimer.capture(window, row)
        #expect(initial != preview && thread.store.thinking == "medium")
        try mouse.release(at: high.midX)
        var flashed = false
        try await eventuallyOnMain("High to remain visible on release", poll: .milliseconds(1)) {
            window.layout()
            if FrameTimer.capture(window, row) != preview { flashed = true }
            return thread.store.thinking == "high"
        }
        try await thread.settle()
        #expect(!flashed && FrameTimer.capture(window, row) == preview)
        reply.open()
        try await eventuallyOnMain("High to be acknowledged") { thread.snapshot.thinking == "high" && !thread.store.busy }
        try await thread.settle()
        #expect(FrameTimer.capture(window, row) == preview)
    }

    @Test func oneRowOfLevelsAndOneSwitchHaveFullHitAreas() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.measuringSegments() }
        }
    }

    @Test func aModelWithoutAFastTierHasNoSpeedRowAndALevelStillChanges() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.choosingWithoutSpeed() }
        }
    }

    @Test func theNewThreadPageSwitchesSpeedFromTheSamePopover() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.switchingSpeedOnTheNewThreadPage() }
        }
    }

    @Test func theNewThreadPickerFitsAShortWindowWithThinkingAndSpeedInReach() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.fittingAShortWindow() }
        }
    }

    @Test func theSameRunningModelFollowsItsHarnessAcrossSwitchAndRemount() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.sameModelIdentity() }
        }
    }

    @MainActor private static func sameModelIdentity() async throws {
        AccessibilityNode.enable()
        let shared = "anthropic/claude-opus-5-6"
        let thread = ComposerThread(model: shared, running: true, harness: .kestrel)
        defer { thread.close() }
        try await thread.waitUntilReady()
        func expectHarness(_ name: String) async throws {
            try await eventuallyOnMain("the composer to identify " + name) {
                thread.window.layout()
                return thread.window.elements().contains {
                    $0.label == "Model settings: " + shared && $0.help?.contains(name) == true
                }
            }
        }
        try await expectHarness("Kestrel")
        thread.updateHarness(.pi)
        try await expectHarness("Pi")
        thread.updateHarness(.kestrel)
        try await expectHarness("Kestrel")
        thread.remount()
        try await thread.waitUntilReady()
        try await expectHarness("Kestrel")
        await thread.setRunning(false)
        try await expectHarness("Kestrel")
    }

    @Test func anExistingThreadCannotAddItsDisabledHarnessBackToTheRail() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.disabledHarness() }
        }
    }

    @MainActor
    static func disabledHarness() async throws {
        AccessibilityNode.enable()
        let listing = ModelListing(models: ["acme/pi-only"], defaultModel: "acme/pi-only")
        let thread = ComposerThread(harnessListing: listing, harness: .kestrel)
        defer { thread.close() }
        try await thread.waitUntilReady()
        try await openPopover(thread, chip: "Model settings: anthropic/claude-opus-4-5")
        try await eventuallyOnMain("the Pi-only catalog to load") { thread.window.element("acme/pi-only") != nil }
        #expect(thread.window.element("Kestrel") == nil)
        try thread.window.press("acme/pi-only")
        try await eventuallyOnMain("the choice to switch explicitly to Pi") {
            thread.requests.contains { if case .setModel(_, _, _, let id) = $0 { id == "pi:acme/pi-only" } else { false } }
        }
    }

    @Test func aModelOnAnotherHarnessSwitchesTheThreadsHarness() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.switchingHarness() }
        }
    }

    /// A pi thread's picker has the rail New thread has: Kestrel's models a click away, none dimmed, and picking one sends the
    /// thread's model change the Kestrel model led by its harness.
    @MainActor
    static func switchingHarness() async throws {
        AccessibilityNode.enable()
        let listing = ModelListing(models: ["anthropic/claude-opus-4-5"], defaultModel: "anthropic/claude-opus-4-5",
                                   contexts: ["kestrel:openai/gpt-6.1": "400K"],
                                   newThreadModels: ["anthropic/claude-opus-4-5", "kestrel:openai/gpt-6.1"])
        let thread = ComposerThread(harnessListing: listing)
        defer { thread.close() }
        try await thread.waitUntilReady()
        try await openPopover(thread, chip: "Model settings: anthropic/claude-opus-4-5")
        try await eventuallyOnMain("the rail to list Kestrel") { thread.window.element("Kestrel") != nil }
        #expect(thread.window.element("anthropic/claude-opus-4-5, current") != nil, "it opens on the thread's harness")
        try thread.window.press("Kestrel")
        try await eventuallyOnMain("Kestrel's models") { thread.window.element("openai/gpt-6.1") != nil }
        try thread.window.press("openai/gpt-6.1")
        try await eventuallyOnMain("the model change to name Kestrel") {
            thread.requests.contains { if case .setModel(_, _, _, let id) = $0 { id == "kestrel:openai/gpt-6.1" } else { false } }
        }
        #expect(thread.window.element("Model, thinking and speed") == nil, "picking a model closes the picker")
    }

    @Test func modelSearchTakesTheKeyboardFromTheChipAndChoosesWithArrowAndReturn() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent]) {
            await completingScenario {
                // Only the preview files differ by appearance.
                let previewing = ProcessInfo.processInfo.environment["SHEPHERD_PREVIEW_DIR"] != nil
                for dark in previewing ? [false, true] : [false] { try await Self.searchingModels(dark: dark) }
            }
        }
        expectScenarioCompleted(result)
    }

    @MainActor
    static func searchingModels(dark: Bool) async throws {
        AccessibilityNode.enable()
        let models = ["fixture/one", "fixture/two"].map { PiModelCatalog.Entry(id: $0, context: "200K", reasoning: false) }
        let thread = ComposerThread(models: models, dark: dark, focused: true)
        defer { thread.close() }
        try await thread.waitUntilReady()
        thread.store.draft = "Preserve my words"
        let chip = try thread.window.press("Model settings: anthropic/claude-opus-4-5")
        try await thread.settle()
        #expect(ControlPress.undersized([chip], minimum: .desktop).isEmpty)
        #expect(thread.window.element("Choose a model") == nil, "one popover: no second picker")
        #expect(RecentModels.load(thread.modelDefaults).isEmpty)
        #expect(thread.window.element("fixture/one") != nil && thread.window.element("fixture/two") != nil, "it opens on pi's models")
        #expect(thread.window.element("Sign in to another provider…") != nil, "the list ends in the sign-in row")
        let search = try #require(thread.focusedEditor)
        #expect(search.string.isEmpty)
        func capture(_ state: String) throws {
            guard let path = ProcessInfo.processInfo.environment["SHEPHERD_PREVIEW_DIR"] else { return }
            let directory = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let host = thread.window.host
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let png = try #require(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: directory.appendingPathComponent("composer-model-\(state)-\(dark ? "dark" : "light").png"))
        }
        try capture("settings")
        thread.type("no-such-model")
        try await thread.settle()
        #expect(thread.window.elements().contains { $0.role == "AXStaticText" && $0.value == "No matching models" })
        try capture("no-matches")
        search.insertText("", replacementRange: NSRange(location: 0, length: (search.string as NSString).length))
        try await thread.settle()
        #expect(thread.window.element("fixture/one") != nil, "clearing search shows the harness's models again")
        thread.type("fixture/")
        try await thread.settle()
        #expect(thread.store.draft == "Preserve my words")
        func key(_ code: UInt16, _ characters: String) throws {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: thread.window.window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
            // Local offscreen dispatch reaches SwiftUI's key handlers; nothing is posted.
            thread.window.window.sendEvent(event)
            #expect(!thread.window.window.isKeyWindow)
        }
        #expect(thread.window.element("fixture/one") != nil && thread.window.element("fixture/two") != nil, "search finds every matching model")
        #expect(thread.window.element("Sign in to another provider…") == nil, "a search lists models alone")
        try capture("search")
        let options = ModelCatalog(models).settingsSearchModels
        let expected = try #require(options.dropFirst().first).id
        try key(125, "\u{f701}")
        try await thread.settle()
        try key(126, "\u{f700}")
        try await thread.settle()
        try key(125, "\u{f701}")
        try await thread.settle()
        try key(36, "\r")
        try await eventuallyOnMain("the highlighted model to reach the host") {
            thread.requests.contains { if case .setModel(_, _, _, let id) = $0 { id == expected } else { false } }
        }
        try await eventuallyOnMain("the selected model to update the thread") { thread.store.model == expected }
        try await eventuallyOnMain("the composer to regain its keyboard") { thread.focusedEditor?.string == "Preserve my words" }
        #expect(RecentModels.load(thread.modelDefaults).first?.id == expected)
        let chosen = thread.store.model
        thread.openModelPicker()
        try await thread.settle()
        try key(53, "\u{1b}")
        try await eventuallyOnMain("Escape to return to the draft") { thread.focusedEditor?.string == "Preserve my words" }
        #expect(thread.store.model == chosen)
    }

    // MARK: Scenarios

    private static let chip = "Model settings: openai/gpt-6-luna"

    /// Opens the popover through the button, as a click would.
    @MainActor
    private static func openPopover(_ thread: ComposerThread, chip label: String = chip) async throws {
        try thread.window.press(label)
        try await thread.settle()
    }

    private static func tier(_ tier: String, in requests: [NativeThreadRequest]) -> Bool {
        requests.contains { if case .setServiceTier(_, _, _, let sent) = $0 { sent == tier } else { false } }
    }

    /// Standard to Fast to Standard: the host gets each, the thread and the button follow, and the
    /// popover stays open through both.
    @MainActor
    static func switchingSpeed() async throws {
        AccessibilityNode.enable()
        let thread = ComposerThread(speed: true)
        defer { thread.close() }
        try await thread.waitUntilReady()
        let button = { thread.window.element(Self.chip) }
        #expect(button()?.value == "Medium", "Standard draws no Fast mark on the button")
        try await openPopover(thread)
        let speed = { ControlPress.controls(in: "Speed", under: thread.window.host) }
        #expect(speed().map(\.label) == ["Fast"])
        #expect(speed().first?.value == "Standard")

        #expect(thread.window.element("openai/gpt-6-luna, current, offers Fast") != nil, "the model row with a Fast tier wears the bolt")
        thread.type("no-such-model")
        try await thread.settle()
        #expect(thread.window.elements().contains { $0.role == "AXStaticText" && $0.value == "No matching models" },
                "thinking and speed remain usable during search")
        try thread.window.press("High", in: "Thinking")
        try await eventuallyOnMain("the thinking level to change during search") { thread.store.thinking == "high" }
        try await eventuallyOnMain("the button to show the changed thinking level") { button()?.value == "High" }
        // The accessibility value changes before the chip finishes laying out its shorter title.
        try await thread.settle()
        let plainWidth = try #require(button()).frame.width

        try thread.window.press("Fast", in: "Speed")
        try await eventuallyOnMain("the thread to say Fast") { thread.store.serviceTier == .fast }
        #expect(tier("fast", in: thread.requests), "the host was asked for Fast")
        try await eventuallyOnMain("the button to carry the Fast mark") { button()?.value == "High, Fast" }
        try await eventuallyOnMain("the bolt to widen the button") { (button()?.frame.width ?? 0) > plainWidth }
        #expect(speed().first?.value == "Fast", "the open picker reflects the new tier")

        try thread.window.press("Fast", in: "Speed")
        try await eventuallyOnMain("the thread to say Standard") { thread.store.serviceTier == .standard }
        #expect(tier("standard", in: thread.requests))
        try await eventuallyOnMain("the button to lose the Fast mark") { button()?.value == "High" }
        try await eventuallyOnMain("the button to narrow again") { button()?.frame.width == plainWidth }
    }

    @MainActor
    static func measuringSegments() async throws {
        AccessibilityNode.enable()
        let thread = ComposerThread(speed: true, thinkingLevels: ["off", "minimal", "low", "medium", "high", "xhigh", "max"])
        defer { thread.close() }
        try await thread.waitUntilReady()
        try await openPopover(thread)

        let track = try #require(thread.window.elements().first { $0.role == "AXGroup" && $0.label == "Thinking" }).frame
        let levels = thread.window.buttons(in: "Thinking")
        try #require(levels.map(\.label) == ["Off", "Minimal", "Low", "Medium", "High", "Extra high", "Max"])
        for (index, level) in levels.enumerated() {
            let share = track.width / CGFloat(levels.count)
            #expect(abs(level.frame.minX - track.minX - CGFloat(index) * share) <= 1)
            #expect(abs(level.frame.width - share) <= 1)
            #expect(abs(level.frame.midY - track.midY) <= 1)
            #expect(level.frame.height >= SH.Height.controlS)
        }
        let controls = ["Speed", "Thinking"].flatMap { ControlPress.controls(in: $0, under: thread.window.host) }
        try #require(controls.count == 8, "seven levels and one switch")
        #expect(ControlPress.undersized(controls, minimum: .desktop).isEmpty,
                "full desktop hit areas: \(ControlPress.undersized(controls, minimum: .desktop))")
    }

    /// A model that offers no raised tier has no Speed row (and no bolt), a level changes while the
    /// popover stays open, and the harness's models are in the same popover.
    @MainActor
    static func choosingWithoutSpeed() async throws {
        AccessibilityNode.enable()
        let thread = ComposerThread(thinkingLevels: ["low", "medium", "high", "xhigh"])
        defer { thread.close() }
        try await thread.waitUntilReady()
        let label = "Model settings: anthropic/claude-opus-4-5"
        try await openPopover(thread, chip: label)
        let all = thread.window.elements()
        #expect(!all.contains { $0.label == "SPEED" || $0.label == "Speed" }, "no Speed row for a model with no Fast tier")
        #expect(!all.contains { $0.label?.contains("offers Fast") == true }, "and no bolt on its row")
        #expect(thread.window.buttons(in: "Thinking").map(\.label) == ["Low", "Medium", "High", "Extra high"])

        try thread.window.press("Extra high", in: "Thinking")
        try await eventuallyOnMain("the thread to say Extra high") { thread.store.thinking == "xhigh" }
        try await eventuallyOnMain("the button to say Extra high") { thread.window.element(label)?.value == "Extra high" }
        #expect(thread.window.element("Model, thinking and speed") != nil, "a level leaves the popover open")

        // The models are in the same popover: no All models… hands over to a second picker.
        #expect(thread.window.element("All models…") == nil)
        #expect(thread.window.element("Choose a model") == nil)
        #expect(thread.window.element("Pi") != nil, "the rail names the thread's harness")
    }

    /// A 700pt window (and 800pt) has less room under New thread's card than the picker's board height: the picker takes the room
    /// there, its list scrolls, and its search, Thinking and Speed stay inside the window and answer a press.
    @MainActor
    static func fittingAShortWindow() async throws {
        AccessibilityNode.enable()
        try StubPi.installAsEngine()
        let listing = ModelListing(models: (1...12).map { "openai/gpt-5-\($0)" } + ["anthropic/claude-opus-5"], defaultModel: "openai/gpt-5-1",
                                   thinkingLevels: ["openai/gpt-5-1": ["off", "low", "medium", "high", "xhigh"]],
                                   serviceTiers: ["openai/gpt-5-1": ["standard", "fast"]], contexts: ["openai/gpt-5-1": "400K"])
        let app = try AppHarness(modelCatalog: { listing })
        defer { app.stop() }
        let vm = try await app.start(with: ShepherdState(spaces: [Fixture.space(path: app.dir.path)]))
        vm.openNewThread()
        let draft = vm.newThread
        try await eventuallyOnMain("creation capabilities to load") { !draft.loadingDefaults }
        draft.setModel("openai/gpt-5-1")
        for height in [700.0, 800] {
            let window = OffscreenWindow(size: CGSize(width: 1000, height: height), dark: false, NewThreadPage(vm: vm, chrome: PageHeaderChrome()))
            defer { window.close() }
            let label = "Model settings: openai/gpt-5-1"
            try await eventuallyOnMain("the page's model-settings button") { window.element(label) != nil }
            try window.press(label)
            try await eventuallyOnMain("the popover at \(Int(height))pt") { ControlPress.controls(in: "Speed", under: window.host).count == 1 }
            let bounds = window.window.frame
            func inside(_ frame: CGRect) -> Bool { frame.minY >= bounds.minY - 0.5 && frame.maxY <= bounds.maxY + 0.5 }
            let segments = window.buttons(in: "Thinking") + ControlPress.controls(in: "Speed", under: window.host).map(\.node)
            #expect(segments.count == 6, "five levels and one switch: \(segments.map(\.label))")
            let outside = segments.filter { !inside($0.frame) }.map { "\($0.label ?? "?") \($0.frame)" }
            #expect(outside.isEmpty, "Thinking and Speed are inside the \(Int(height))pt window \(bounds): \(outside)")
            let search = try #require(window.elements().first { $0.role == "AXTextField" }, "the picker's search")
            #expect(inside(search.frame), "the search is inside the window: \(search.frame) in \(bounds)")
            try window.press("High", in: "Thinking")
            try await eventuallyOnMain("the draft to think High at \(Int(height))pt") { draft.thinkingLevel(vm) == .high }
            try window.press("Fast", in: "Speed")
            try await eventuallyOnMain("the draft to say Fast at \(Int(height))pt") { draft.serviceTier == .fast }
            try window.press("Fast", in: "Speed")
            try await eventuallyOnMain("the draft to say Standard at \(Int(height))pt") { draft.serviceTier == .standard }
            try window.press("Medium", in: "Thinking")
            try await eventuallyOnMain("the draft to think Medium at \(Int(height))pt") { draft.thinkingLevel(vm) == .medium }
        }
    }

    /// The New thread page's composer takes the same popover, and its draft follows.
    @MainActor
    static func switchingSpeedOnTheNewThreadPage() async throws {
        AccessibilityNode.enable()
        try StubPi.installAsEngine()
        let listing = ModelListing(models: ["openai/gpt-5", "fixture/plain"], defaultModel: "openai/gpt-5", withoutThinking: ["fixture/plain"],
                                   thinkingLevels: ["openai/gpt-5": ["off", "low", "medium", "high", "xhigh", "max"]],
                                   serviceTiers: ["openai/gpt-5": ["standard", "fast"]], contexts: ["openai/gpt-5": "400K"])
        let app = try AppHarness(modelCatalog: { listing })
        defer { app.stop() }
        let space = Fixture.space(path: app.dir.path)
        let vm = try await app.start(with: ShepherdState(spaces: [space]))
        vm.openNewThread()
        let draft = vm.newThread
        try await eventuallyOnMain("creation capabilities to load") { !draft.loadingDefaults }
        draft.setModel("openai/gpt-5")
        let window = OffscreenWindow(size: CGSize(width: 1000, height: 700), dark: true, NewThreadPage(vm: vm, chrome: PageHeaderChrome()))
        defer { window.close() }
        let label = "Model settings: openai/gpt-5"
        func button() -> AccessibilityNode? { window.element(label) }
        try await eventuallyOnMain("the page's model-settings button") { button() != nil }

        try window.press(label)
        try await eventuallyOnMain("the popover") { ControlPress.controls(in: "Speed", under: window.host).count == 1 }
        try window.press("Fast", in: "Speed")
        try await eventuallyOnMain("the draft to say Fast") { draft.serviceTier == .fast }
        try await eventuallyOnMain("the button to carry the Fast mark") { button()?.value?.hasSuffix("Fast") == true }
        #expect(ControlPress.controls(in: "Speed", under: window.host).first?.value == "Fast")
        try window.press("Fast", in: "Speed")
        try await eventuallyOnMain("the draft to say Standard") { draft.serviceTier == .standard }
        try await eventuallyOnMain("the button to lose the Fast mark") { button()?.value?.hasSuffix("Fast") == false }
    }
}
