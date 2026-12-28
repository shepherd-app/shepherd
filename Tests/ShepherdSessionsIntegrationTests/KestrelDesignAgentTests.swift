import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

/// A design's agent on Kestrel, run for real as New design starts one with a Kestrel model picked: the real `SessionServer`
/// starts Kestrel against the scripted provider (`KestrelHost`), and the agent works on its design with the same tools, words,
/// skill and facts as pi's design extension gives pi's (`ShepherdTools.design`, `DesignLiveContext`), its helpers use the
/// design tools through it (`HostChildren+DesignRelay`), and a design's agent on pi moves to Kestrel and back.
@Suite("A design's agent on Kestrel", .integrationTimeLimit,
       .enabled(if: StagedPiEngine.found != nil, "stage the engine: python3 scripts/pi_engine.py stage"))
struct KestrelDesignAgentTests {
    /// A 1×1 PNG, as the app's renderer answers a board's picture.
    static let picture = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="

    /// The fixture model as an engine that reports reasoning levels lists it: the design
    /// starts below pick thinking explicitly, which needs known levels to validate.
    static let listedModels = #"{"version":1,"models":[{"provider":"fixture","id":"fixture","images":true,"thinkingLevels":["low","high"]}]}"#

    static func json(_ value: Any) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
    }

    /// The model's tool call: what the scripted provider makes the model call.
    static func call(_ tool: String, _ arguments: [String: Any] = [:]) -> String { "call \(tool) \(json(arguments))" }

    static func hosting(_ launch: AgentLaunchSettings) -> ThreadHosting {
        ThreadHosting(defaults: {
            ThreadHosting.Defaults(model: nil, thinking: .off, serviceTier: .standard, worktreeBaseMode: .head, worktreeFetchBeforeCreate: false)
        }, launch: { launch }, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) })
    }

    /// A design, and its agent started on `model` as New design starts it (`startDesignAgent`, the host's own path).
    static func design(_ kestrel: KestrelHost, model: String = "kestrel:fixture/fixture",
                       launch: AgentLaunchSettings = AgentLaunchSettings()) async throws -> (design: DesignID, thread: KestrelThread) {
        let design = Design(name: "Checkout funnel", createdAt: 1_000)
        _ = try await kestrel.host.server.createDesign(design)
        let agent = try await kestrel.host.server.startDesignAgent(design, brief: nil, options: .init(model: model, thinking: .off),
                                                                   hosting: hosting(launch))
        return (design.id, try kestrel.thread(agent))
    }

    /// Renders as the app's renderer does, with a picture.
    static func render(_ kestrel: KestrelHost) {
        kestrel.host.server.onDesignRender = { job, respond in
            respond(.success(DesignRendered(image: BrowserImage(data: picture, mimeType: "image/png"), text: "\(job.path.rawValue) · 390×844")))
        }
    }

    /// One call by the model, and what it answered.
    static func ask(_ thread: KestrelThread, _ text: String, after snapshot: NativeThreadSnapshot) async throws -> (String, NativeThreadSnapshot) {
        let before = snapshot.messages.count
        _ = try await thread.send(text, from: snapshot)
        let settled = try await thread.settled(text) { $0.messages.count >= before + 2 && $0.messages.last?.role == "assistant" }
        return (settled.messages.last?.blocks.last?.text ?? "", settled)
    }

    /// The design's agent reads its design, writes a board, places it and sees it: the tools pi's design extension gives,
    /// answered by the host as the agent's own, the board on the design's files and the picture reaching the model. Before
    /// each run it is told what pi's is (who it is, its skill, its design's boards as they are now), and its status is the
    /// Designs page's.
    @Test func aDesignsAgentOnKestrelReadsWritesAndSeesItsDesign() async throws {
        let kestrel = try await KestrelHost.launch(listedModels: Self.listedModels)
        defer { kestrel.stop() }
        Self.render(kestrel)
        let (design, thread) = try await Self.design(kestrel)
        let agent = try #require(kestrel.host.server.state.agents.first { $0.id == thread.agent.id })
        #expect(agent.engine == .kestrel && agent.designID == design)
        #expect(kestrel.host.server.state.designs.first { $0.id == design }?.agentID == agent.id)
        var s = try await thread.ready()

        // Its tools: the design agent's, and none of a thread's that pi's design agent doesn't get.
        var answer: String
        (answer, s) = try await Self.ask(thread, Self.call("no_such_tool"), after: s)
        let tools = Set(answer.dropFirst("Not offered: ".count).split(separator: ",").map(String.init))
        let drawing = ["design_read", "board_write", "board_edit", "boards_edit", "board_search", "board_render", "board_interact", "design_export",
                      "board_extract", "checkpoint_create", "checkpoint_list", "checkpoint_restore", "canvas_update", "design_check",
                      "comment_list", "comment_reply", "markup_propose", "system_read", "system_write"]
        #expect(tools.isSuperset(of: drawing), "\(answer)")
        #expect(tools.isDisjoint(with: ["design_list", "design_create", "system_create", "design_get", "design_note", "terminal_list", "notify",
                                        "review_diff", "browser_tabs", "agent_spawn", "describe_tool"]), "\(answer)")
        #expect(tools.contains("skill"), "the design skill is offered")

        // Told what pi's design agent is told, and its skill listed.
        let id = design.rawValue
        (answer, s) = try await Self.ask(thread, "system You are the design agent for design \(id) | shepherd-design: How to draw and revise a Shepherd design"
                                                + " | Read the shepherd-design skill (\(DesignLiveContext.skillFile)) | Title: \"Checkout funnel\" | No boards yet.", after: s)
        #expect(answer == "yes,yes,yes,yes,yes", "\(answer)")
        #expect(FileManager.default.fileExists(atPath: DesignLiveContext.skillFile), "the skill the facts name is there to read")

        (answer, s) = try await Self.ask(thread, Self.call("design_read"), after: s)
        #expect(answer.hasPrefix("Design \"Checkout funnel\" at revision "), "\(answer)")

        let board = DesignTests.board()
        (answer, s) = try await Self.ask(thread, Self.call("board_write", ["path": "A.dc.html", "source": board]), after: s)
        let folder = try #require(kestrel.host.server.designs.projectFolder(for: design))
        #expect(try String(contentsOf: folder.appendingPathComponent("A.dc.html"), encoding: .utf8) == board, "\(answer)")
        (answer, s) = try await Self.ask(thread, Self.call("canvas_update", ["changes": ["boards": ["A.dc.html": ["x": 0, "y": 0, "w": 390, "h": 844, "title": "A · Funnel first"]]]]), after: s)
        #expect(answer.hasPrefix("Updated the canvas"), "\(answer)")

        // The picture reaches the model, beside the words.
        (answer, s) = try await Self.ask(thread, Self.call("board_render", ["path": "A.dc.html"]), after: s)
        #expect(answer.hasPrefix("A.dc.html · 390×844") && answer.hasSuffix("[1 image]"), "\(answer)")

        // The next run's facts hold the board as it is now.
        (answer, s) = try await Self.ask(thread, "system Boards, back to front: | - A.dc.html \"A · Funnel first\" · 390×844 at (0, 0) | No boards yet.", after: s)
        #expect(answer == "yes,yes,no", "\(answer)")

        // Its status is the Designs page's: drawing while it runs, done after.
        _ = try await thread.send("slow please", from: s)
        try await eventually("the agent to read as working") { kestrel.host.server.state.agents.first { $0.id == agent.id }?.status == .working }
        _ = try await thread.settled("the slow reply") { $0.messages.last?.blocks.first?.text.contains("word59") == true }
        try await eventually("the agent to read as done") { kestrel.host.server.state.agents.first { $0.id == agent.id }?.status == .done }
    }

    /// The drafter helper, and a Kestrel design agent ready on a design holding board A.
    private static func drafterDesign(_ kestrel: KestrelHost) async throws -> (thread: KestrelThread, ready: NativeThreadSnapshot) {
        render(kestrel)
        try drafter(kestrel.host.server.pi.files.sharedSubagents)
        var settings = AgentLaunchSettings()
        settings.nativeSubagents = true
        let (design, thread) = try await Self.design(kestrel, launch: settings)
        _ = try await kestrel.host.server.writeDesignBoard(design, path: try DesignTests.path("A.dc.html"), source: DesignTests.board(), baseRevision: nil)
        return (thread, try await thread.ready())
    }

    /// A design agent's helper on Kestrel uses the design tools its profile lists through its parent, on the parent's
    /// connection, as a pi design agent's helpers do; a tool the profile didn't list it is never offered.
    @Test func aKestrelHelperUsesItsDesignAgentsToolsThroughIt() async throws {
        let kestrel = try await KestrelHost.launch(listedModels: Self.listedModels)
        defer { kestrel.stop() }
        let (thread, ready) = try await Self.drafterDesign(kestrel)

        _ = try await thread.send(Self.call("shepherd_child_start", ["task": Self.call("board_render", ["path": "A.dc.html"]), "agent": "drafter",
                                                                    "model": "kestrel:fixture/fixture"]), from: ready)
        let done = try await thread.settled("the helper's result") { HostChildrenTests.row($0)?.state == "complete" && $0.messages.count >= 3 }
        let run = try #require(HostChildrenTests.row(done))
        let output = run.output ?? ""
        #expect(output.hasPrefix("A.dc.html · 390×844") && output.hasSuffix("[1 image]"), "\(output)")

        // A tool its profile doesn't list isn't offered.
        _ = try await thread.send(Self.call("shepherd_child_start", ["task": Self.call("canvas_update", ["changes": [:]]), "agent": "drafter",
                                                                    "model": "kestrel:fixture/fixture"]), from: done)
        let second = try await thread.settled("the second helper") { $0.subagents?.count == 2 && $0.subagents?.allSatisfy { $0.state == "complete" } == true }
        let refused = try #require(second.subagents?.first { $0.runID != run.runID })
        let words = refused.output ?? ""
        #expect(words.hasPrefix("Not offered:") && words.contains("board_render") && !words.contains("canvas_update"), "\(words)")
    }

    /// A Kestrel helper whose model can't view images gets a rendered board's words without the picture, and pi's note on
    /// why, as a pi helper's bridge does for its own model (`pictureForModel`): Kestrel's model list says which can't.
    @Test func aKestrelHelperWhoseModelCantViewImagesGetsTheWordsAlone() async throws {
        let kestrel = try await KestrelHost.launch(listedModels: #"{"version":1,"models":[{"provider":"fixture","id":"fixture","images":true,"thinkingLevels":["low","high"]},"#
                                                   + #"{"provider":"fixture","id":"plain","images":false}]}"#)
        defer { kestrel.stop() }
        let (thread, ready) = try await Self.drafterDesign(kestrel)

        _ = try await thread.send(Self.call("shepherd_child_start", ["task": Self.call("board_render", ["path": "A.dc.html"]), "agent": "drafter",
                                                                    "model": "kestrel:fixture/plain"]), from: ready)
        let done = try await thread.settled("the helper's result") { HostChildrenTests.row($0)?.state == "complete" && $0.messages.count >= 3 }
        let output = try #require(HostChildrenTests.row(done)).output ?? ""
        #expect(output.hasPrefix("A.dc.html · 390×844") && output.hasSuffix(HostChildren.pictureWithheld), "\(output)")
        #expect(!output.contains(" image]") && !output.contains(" images]"), "no picture reached the model: \(output)")
    }

    /// The same through a pi helper: its bridge registers the relayed tool, and the call comes up its channel to the parent.
    @Test func aPiHelperUsesItsKestrelDesignAgentsToolsThroughIt() async throws {
        let staged = try #require(StagedPiEngine.found)
        let directory = try makeScratchDirectory("design-children-pi")
        let engine = try #require(BundledPiEngine(contents: staged.package.deletingLastPathComponent().deletingLastPathComponent()))
        let pi = PiSetup(engine: .bundled(engine), home: directory.appendingPathComponent("pi"), userHome: directory.appendingPathComponent("home").path)
        let kestrel = try await KestrelHost.launch(pi: pi, listedModels: Self.listedModels)
        defer { kestrel.stop() }
        try kestrel.installPiFixture(input: ["text", "image"])
        try Self.drafter(pi.files.sharedSubagents)
        var settings = AgentLaunchSettings()
        settings.nativeSubagents = true
        let (_, thread) = try await Self.design(kestrel, launch: settings)
        let ready = try await thread.ready()

        _ = try await thread.send(Self.call("shepherd_child_start", ["task": Self.call("design_read"), "agent": "drafter", "model": "fixture/fixture"]), from: ready)
        let done = try await thread.settled("the pi helper's result") { HostChildrenTests.row($0)?.state == "complete" && $0.messages.count >= 3 }
        let run = try #require(HostChildrenTests.row(done))
        #expect(run.sessionFile?.hasSuffix("session.jsonl") == true, "a pi helper")
        #expect(run.output?.hasPrefix("Design \"Checkout funnel\" at revision ") == true, "\(run.output ?? "")")
    }

    /// A design's agent on pi moves to Kestrel with its conversation, works on its design there with the same tools and facts,
    /// and moves back to pi.
    @Test func aDesignsAgentMovesFromPiToKestrelAndBack() async throws {
        let staged = try #require(StagedPiEngine.found)
        let directory = try makeScratchDirectory("design-switch-pi")
        let engine = try #require(BundledPiEngine(contents: staged.package.deletingLastPathComponent().deletingLastPathComponent()))
        let pi = PiSetup(engine: .bundled(engine), home: directory.appendingPathComponent("pi"), userHome: directory.appendingPathComponent("home").path)
        let kestrel = try await KestrelHost.launch(pi: pi, listedModels: Self.listedModels)
        defer { kestrel.stop() }
        try kestrel.installPiFixture(input: ["text", "image"])
        kestrel.host.server.setHarnesses(["kestrel": true])
        // pi creates auth.json and models-store.json on its first boot, which moves the
        // launch identity under the probe: warm the home once before the design starts.
        _ = await kestrel.host.server.launchInventory()
        // Both fixtures offer fixture/fixture, which no verified launch resolves
        // unqualified: the design starts on pi's, then moves as before.
        let (design, thread) = try await Self.design(kestrel, model: "pi:fixture/fixture")
        #expect(kestrel.host.server.state.agents.first { $0.id == thread.agent.id }?.engine == nil, "on pi")
        var s = try await thread.ready()
        var answer: String
        (answer, s) = try await Self.ask(thread, Self.call("design_read"), after: s)
        #expect(answer.hasPrefix("Design \"Checkout funnel\" at revision "), "pi's design agent reads its design: \(answer)")

        #expect(try await HandOff.pick("kestrel:fixture/fixture", thread, s).failureCode == nil)
        #expect(kestrel.host.server.state.agents.first { $0.id == thread.agent.id }?.engine == .kestrel)
        s = try await HandOff.snapshot(thread, "the design's agent on Kestrel") { $0.messages.contains(where: HandOff.isSwitch) && !$0.running }
        #expect(s.messages.last?.blocks.first?.text == "Switched to Kestrel · fixture/fixture")
        (answer, s) = try await Self.ask(thread, Self.call("board_write", ["path": "A.dc.html", "source": DesignTests.board()]), after: s)
        let folder = try #require(kestrel.host.server.designs.projectFolder(for: design))
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("A.dc.html").path), "\(answer)")
        (answer, s) = try await Self.ask(thread, "system You are the design agent for design \(design.rawValue) | A.dc.html", after: s)
        #expect(answer == "yes,yes", "\(answer)")
        (answer, s) = try await Self.ask(thread, "recall", after: s)
        #expect(answer.contains(Self.call("design_read")), "Kestrel has what was said on pi: \(answer)")

        #expect(try await HandOff.pick("pi:fixture/fixture", thread, s).failureCode == nil)
        #expect(kestrel.host.server.state.agents.first { $0.id == thread.agent.id }?.engine == nil)
        s = try await HandOff.snapshot(thread, "the design's agent back on pi") { $0.messages.filter(HandOff.isSwitch).count == 2 && !$0.running }
        (answer, s) = try await Self.ask(thread, Self.call("design_read", ["path": "A.dc.html"]), after: s)
        #expect(answer.contains("A.dc.html"), "pi's design agent reads the board Kestrel wrote: \(answer)")
    }

    /// A profile whose tools include some of the design agent's.
    static func drafter(_ folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "---\nname: drafter\ndescription: Draws boards\ntools: [read, design_read, board_render]\nsystemPromptMode: append\n---\n\nDraw what you are asked.\n"
            .write(to: folder.appendingPathComponent("drafter.md"), atomically: true, encoding: .utf8)
    }
}
