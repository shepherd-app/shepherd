import AppKit
import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions

/// Frames as `codex app-server` 0.154.0's generated types shape them. No CLI, account or service is involved.
@Suite("Codex session protocol")
struct CodexAdapterTests {
    private static func png(width: Int = 8, height: Int = 8) -> Data {
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
                                      hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        return bitmap.representation(using: .png, properties: [:])!
    }

    final class Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("codex-\(UUID())")
        var host = [CodexFrame]()
        var failUserStart = false
        struct Interrupted: Error {}
        var server = [CodexFrame]()
        var time = Date(timeIntervalSince1970: 2_000_000_000)

        var environment: [String: String] {
            ["SHEPHERD_CODEX_HOME": directory.path, "SHEPHERD_CODEX_BINARY": "/fixture/codex",
             "SHEPHERD_CODEX_SESSION": "thread", "SHEPHERD_CODEX_ACCESS": "full", "SHEPHERD_CODEX_THINKING": "high"]
        }
        deinit { try? FileManager.default.removeItem(at: directory) }

        func bridge(_ extra: [String: String] = [:], hookCommand: String? = nil) throws -> CodexBridge {
            let config = try CodexConfiguration(environment: environment.merging(extra) { _, new in new }, cwd: "/fixture",
                                                hookCommand: hookCommand)
            return try CodexBridge(configuration: config, now: { [unowned self] in time },
                                   host: { [unowned self] frame in
                                       if failUserStart, frame["type"] as? String == "message_start",
                                          (frame["message"] as? CodexFrame)?["role"] as? String == "user" {
                                           throw Interrupted()
                                       }
                                       host.append(frame)
                                   }, server: { [unowned self] in server.append($0) })
        }

        func requests(_ method: String) -> [CodexFrame] { server.filter { $0["method"] as? String == method } }

        func params(_ method: String) throws -> CodexFrame {
            try #require(requests(method).last?["params"] as? CodexFrame)
        }

        func answer(_ bridge: CodexBridge, _ method: String, _ result: CodexFrame) throws {
            let id = try #require(requests(method).last?["id"] as? Int)
            try bridge.receiveServer(["id": id, "result": result])
        }

        func refuse(_ bridge: CodexBridge, _ method: String, _ message: String, data: CodexFrame? = nil, code: Int = -32600) throws {
            let id = try #require(requests(method).last?["id"] as? Int)
            var error: CodexFrame = ["code": code, "message": message]
            error["data"] = data
            try bridge.receiveServer(["id": id, "error": error])
        }

        /// What a full-access thread asks for: to be asked, so an MCP server's questions reach the person.
        static var full: CodexFrame { ["granular": ["sandbox_approval": true, "rules": false, "mcp_elicitations": true]] }

        static func opened(_ thread: String, sandbox: String = "dangerFullAccess", approval: Any = Fixture.full) -> CodexFrame {
            ["thread": ["id": thread], "model": "gpt-fixture", "approvalPolicy": approval, "approvalsReviewer": "user",
             "sandbox": ["type": sandbox, "networkAccess": false] as CodexFrame]
        }

        /// Signs in and lists the models, up to the thread request.
        func greet(_ bridge: CodexBridge) throws {
            try bridge.initialize()
            try answer(bridge, "initialize", ["userAgent": "fixture"])
            try answer(bridge, "account/read", ["account": ["type": "apiKey"], "requiresOpenaiAuth": true])
            let efforts = ["medium", "high"].map { ["reasoningEffort": $0] }
            try answer(bridge, "model/list", ["data": [
                ["model": "gpt-fixture", "isDefault": true, "defaultReasoningEffort": "medium",
                 "supportedReasoningEfforts": efforts, "serviceTiers": [["id": "priority"]]] as CodexFrame,
                ["model": "gpt-small", "defaultReasoningEffort": "medium", "supportedReasoningEfforts": [["reasoningEffort": "medium"]]] as CodexFrame,
            ]])
        }

        func open(_ extra: [String: String] = [:], thread: String = "native") throws -> CodexBridge {
            let bridge = try self.bridge(extra)
            try greet(bridge)
            try answer(bridge, "thread/start", Self.opened(thread))
            host.removeAll()
            return bridge
        }

        func send(_ bridge: CodexBridge, _ text: String, id: String, behavior: String? = nil) throws {
            var frame: CodexFrame = ["type": "prompt", "id": id, "message": text]
            frame["streamingBehavior"] = behavior
            try bridge.receiveHost(frame)
        }

        func begin(_ bridge: CodexBridge, turn: String) throws {
            try answer(bridge, "turn/start", ["turn": ["id": turn]])
        }

        func complete(_ bridge: CodexBridge, turn: String, status: String = "completed", info: Any? = nil) throws {
            var value: CodexFrame = ["id": turn, "status": status]
            if let info { value["error"] = ["message": "server prose", "codexErrorInfo": info] as CodexFrame }
            try bridge.receiveServer(["method": "turn/completed", "params": ["threadId": "native", "turn": value] as CodexFrame])
        }

        func item(_ bridge: CodexBridge, _ method: String, turn: String, _ item: CodexFrame) throws {
            try bridge.receiveServer(["method": method, "params": ["threadId": "native", "turnId": turn, "item": item] as CodexFrame])
        }

        /// Codex records a message it was sent, the last one by default.
        func read(_ bridge: CodexBridge, turn: String, by method: String = "turn/start") throws {
            let client = try #require(try params(method)["clientUserMessageId"] as? String)
            try item(bridge, "item/completed", turn: turn, ["type": "userMessage", "id": "u-\(client)", "clientId": client,
                                                           "content": [CodexFrame]()])
        }

        /// The steers each `queue_update` named, oldest first.
        var queues: [[String]] { events("queue_update").map { $0["steering"] as? [String] ?? [] } }

        /// What `clear_queue` gives back.
        func clear(_ bridge: CodexBridge) throws -> (steering: [String], followUp: [String]) {
            let id = UUID().uuidString
            try bridge.receiveHost(["type": "clear_queue", "id": id])
            let data = try #require(response(id)?["data"] as? CodexFrame)
            return (data["steering"] as? [String] ?? [], data["followUp"] as? [String] ?? [])
        }

        /// The text of each user message the thread was told of.
        var said: [String] {
            messages.filter { $0["role"] as? String == "user" }
                .compactMap { ($0["content"] as? [CodexFrame])?.first?["text"] as? String }
        }

        func response(_ id: String) -> CodexFrame? { host.first { $0["type"] as? String == "response" && $0["id"] as? String == id } }
        func answered(_ id: String) -> Bool { response(id) != nil }
        func events(_ type: String) -> [CodexFrame] { host.filter { $0["type"] as? String == type } }
        var messages: [CodexFrame] { events("message_end").compactMap { $0["message"] as? CodexFrame } }

        func inputText(_ frame: CodexFrame) -> [String] {
            (frame["input"] as? [CodexFrame] ?? []).compactMap { $0["text"] as? String }
        }

        /// The last turn's input in order, a picture by its address.
        func input() throws -> [String] {
            (try params("turn/start")["input"] as? [CodexFrame] ?? []).compactMap { ($0["text"] ?? $0["url"]) as? String }
        }

        /// Sends "first" with a picture, which Codex takes; the process is gone before it records it.
        func lose(_ bridge: CodexBridge) throws {
            try bridge.receiveHost(["type": "prompt", "id": "lost", "message": "first",
                                    "images": [["type": "image", "mimeType": "image/png", "data": "AA=="]]])
            try begin(bridge, turn: "lost")
            try bridge.disconnected("gone")
        }

        func resume(_ extra: [String: String] = [:]) throws -> CodexBridge {
            let bridge = try self.bridge(extra)
            try greet(bridge)
            try answer(bridge, "thread/resume", Self.opened("native"))
            return bridge
        }
    }

    @Test(arguments: [("full", false, "danger-full-access", "granular"), ("restricted", false, "workspace-write", "on-request"),
                      ("readOnly", false, "read-only", "never"), ("restricted", true, "workspace-write", "never"),
                      ("full", true, "workspace-write", "never"), ("nonsense", false, "workspace-write", "on-request")])
    func startAndResumeAskForExactlyTheirAccess(_ run: (String, Bool, String, String)) throws {
        let (access, helper, sandbox, approval) = run
        let fixture = Fixture()
        var env = ["SHEPHERD_CODEX_ACCESS": access]
        if helper { env["SHEPHERD_CODEX_CHILD_DIR"] = fixture.directory.path }
        let type = ["danger-full-access": "dangerFullAccess", "workspace-write": "workspaceWrite", "read-only": "readOnly"][sandbox]!
        for method in ["thread/start", "thread/resume"] {
            let bridge = try fixture.bridge(env)
            try fixture.greet(bridge)
            let params = try fixture.params(method)
            #expect(params["sandbox"] as? String == sandbox)
            if approval == "granular" {
                #expect((params["approvalPolicy"] as? NSDictionary)?.isEqual(Fixture.full) == true)
            } else {
                #expect(params["approvalPolicy"] as? String == approval)
            }
            #expect(params["approvalsReviewer"] as? String == "user")
            #expect(params["serviceTier"] as? String == "default")
            #expect(params["cwd"] as? String == "/fixture")
            let config = try #require(params["config"] as? CodexFrame)
            #expect((config["agents"] as? CodexFrame)?["enabled"] as? Bool == false)
            #expect((config["features"] as? [String: Bool])?.values.contains(true) == false)
            #expect((config["features"] as? [String: Bool])?.count == 11)
            #expect((config["skills"] as? CodexFrame)?["include_instructions"] as? Bool == false)
            #expect(((config["projects"] as? CodexFrame)?["/fixture"] as? [String: String])?["trust_level"] == "untrusted")
            if method == "thread/resume" {
                #expect(params["threadId"] as? String == "native")
                #expect(params["excludeTurns"] as? Bool == true)
            }
            try fixture.answer(bridge, method, Fixture.opened("native", sandbox: type, approval: approval))
            try fixture.send(bridge, "hello", id: "p")
            try fixture.begin(bridge, turn: "t")
        }
    }

    /// Settings ▸ Codex, in the thread request itself; nothing new when nothing was chosen.
    @Test func chosenSettingsAreInTheThreadRequest() throws {
        func config(_ extra: [String: String]) throws -> CodexFrame {
            let fixture = Fixture()
            let bridge = try fixture.bridge(extra)
            try fixture.greet(bridge)
            return try #require(try fixture.params("thread/start")["config"] as? CodexFrame)
        }
        #expect(try config([:]).keys.sorted() == ["agents", "features", "projects", "skills"])
        let chosen = try config([CodexConfiguration.optionsKey: #"{"answerStyle":"low","memory":"on","webAccess":"live"}"#])
        #expect(chosen["model_verbosity"] as? String == "low")
        #expect(chosen["web_search"] as? String == "live")
        #expect((chosen["features"] as? [String: Bool])?["memories"] == true)
    }

    /// The Keychain holds the person's own Codex sign-ins, and a process with plugins on downloads them as it starts.
    @Test func everyCodexKeepsSignInsInFilesAndStartsWithItsFeaturesOff() {
        let arguments = CodexConfiguration.arguments
        #expect(arguments.first == "app-server")
        let settings = stride(from: 1, to: arguments.count, by: 2).map { arguments[$0...].prefix(2) }
        #expect(settings.allSatisfy { $0.count == 2 && $0.first == "-c" })
        let values = settings.compactMap(\.last)
        #expect(values.prefix(3) == ["cli_auth_credentials_store=\"file\"", "mcp_oauth_credentials_store=\"file\"", "check_for_update_on_startup=false"])
        #expect(values.dropFirst(3).allSatisfy { $0.hasPrefix("features.") && $0.hasSuffix("=false") })
        #expect(values.count == 3 + CodexConfiguration.featuresOff.count)
        #expect(values.contains("features.plugins=false"))
        #expect(CodexConfiguration.serviceArguments == arguments + ["-c", "analytics.enabled=false"])
    }

    /// By these the host finds a thread's commands (`ThreadProcessSweep`), so an update never stops one left running. A thread
    /// started and one resumed are the same launch.
    @Test func onlyAThreadsCommandsCarryItsMarks() throws {
        let fixture = Fixture()
        let thread = ThreadProcessSweep.threadKey, bash = ThreadProcessSweep.bashKey
        func marks(_ extra: [String: String]) throws -> [String] {
            let environment = fixture.environment.merging(extra) { $1 }
            let configuration = try CodexConfiguration(environment: environment, cwd: "/fixture")
            #expect(!configuration.childEnvironment(environment).keys.contains { $0.hasPrefix("SHEPHERD_") })
            #expect(configuration.launchArguments.starts(with: CodexConfiguration.arguments))
            return Array(configuration.launchArguments.dropFirst(CodexConfiguration.arguments.count))
        }

        let helper = try marks([thread: "marker", bash: "attempt", "SHEPHERD_CODEX_CHILD_DIR": fixture.directory.path])
        #expect(helper == ["-c", "shell_environment_policy.set={\(thread)=\"marker\",\(bash)=\"attempt\"}"])

        // Each launch of a thread has a scope of its own, spelled as the sweep looks for it.
        let prefix = "shell_environment_policy.set={\(thread)=\"marker\",\(bash)=\""
        let scopes = try (0..<2).map { _ in
            let setting = try #require(try marks([thread: "marker"]).last)
            #expect(setting.hasPrefix(prefix) && setting.hasSuffix("\"}"))
            // `runsCommand` reads arguments too: codex itself must not look like a command of its thread's.
            #expect(!setting.contains("\(thread)=marker"))
            let scope = String(setting.dropFirst(prefix.count).dropLast(2))
            #expect(UUID(uuidString: scope)?.uuidString.lowercased() == scope)
            return scope
        }
        #expect(Set(scopes).count == 2)

        #expect(try marks([:]).isEmpty)
        #expect(try marks([bash: "attempt"]).isEmpty)
        #expect(try marks([thread: "a\",b=\"c"]).isEmpty)
    }

    /// Codex answers a request that has none with "missing field `params`".
    @Test func everyRequestCarriesItsParams() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try fixture.send(bridge, "hello", id: "p")
        try fixture.begin(bridge, turn: "t")
        try fixture.send(bridge, "nudge", id: "s", behavior: "steer")
        try bridge.receiveHost(["type": "abort", "id": "stop"])
        try fixture.complete(bridge, turn: "t", status: "interrupted")
        try bridge.receiveHost(["type": "set_session_name", "id": "n", "name": "Cedar"])
        try bridge.receiveHost(["type": "compact", "id": "c"])
        let requests = fixture.server.filter { $0["id"] != nil && $0["method"] != nil }
        #expect(requests.compactMap { $0["method"] as? String }
            == ["initialize", "account/read", "model/list", "thread/start", "turn/start", "turn/steer", "turn/interrupt",
                "thread/name/set", "thread/compact/start"])
        for request in requests {
            let method = request["method"] as? String ?? ""
            #expect(request["params"] is CodexFrame, "\(method)")
        }
        #expect(try fixture.params("model/list").isEmpty)
    }

    @Test func aSignedOutCodexStartsNoThread() throws {
        let fixture = Fixture()
        let bridge = try fixture.bridge()
        try bridge.initialize()
        try fixture.answer(bridge, "initialize", [:])
        #expect(fixture.server.contains { $0["method"] as? String == "initialized" })
        #expect(throws: CodexFailure.self) {
            try fixture.answer(bridge, "account/read", ["account": NSNull(), "requiresOpenaiAuth": true])
        }
        #expect(fixture.requests("thread/start").isEmpty)
    }

    @Test(arguments: [("dangerFullAccess", "never", true), ("workspaceWrite", "on-request", false), ("readOnly", "never", false)])
    func aBroaderReplyIsRefusedAndANarrowerOneSaysSo(_ reply: (String, String, Bool)) throws {
        let (sandbox, approval, refused) = reply
        let fixture = Fixture()
        let bridge = try fixture.bridge(["SHEPHERD_CODEX_ACCESS": "restricted"])
        try fixture.greet(bridge)
        let opened = Fixture.opened("native", sandbox: sandbox, approval: approval)
        if refused {
            #expect(throws: CodexFailure.self) { try fixture.answer(bridge, "thread/start", opened) }
            return
        }
        try fixture.answer(bridge, "thread/start", opened)
        #expect(fixture.messages.count == (sandbox == "workspaceWrite" ? 0 : 1))
    }

    /// Only a thread Shepherd asks about can say Codex may ask.
    @Test(arguments: [("full", "workspaceWrite", "on-request", "Shepherd still allows what Codex asks for; some actions may be refused."),
                      ("restricted", "readOnly", "on-request", "It may ask before acting, or refuse."),
                      ("readOnly", "readOnly", "on-request", "It may ask before acting, or refuse.")])
    func aNarrowerThreadSaysWhatThatMeansForIt(_ run: (String, String, String, String)) throws {
        let (access, sandbox, approval, means) = run
        let fixture = Fixture()
        let bridge = try fixture.bridge(["SHEPHERD_CODEX_ACCESS": access])
        try fixture.greet(bridge)
        try fixture.answer(bridge, "thread/start", Fixture.opened("native", sandbox: sandbox, approval: approval))
        #expect(fixture.messages.compactMap { $0["content"] as? String }
            == ["Codex is running this thread with less access than Shepherd asked for, as on a managed Mac. " + means])
    }

    @Test func aPromptDuringATurnWaitsAndIsAnsweredWhenCodexTakesIt() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try fixture.send(bridge, "first", id: "1")
        #expect(!fixture.answered("1"))
        try fixture.send(bridge, "second", id: "2")
        try fixture.begin(bridge, turn: "t1")
        try fixture.read(bridge, turn: "t1")
        #expect(fixture.requests("turn/start").count == 1)
        #expect(!fixture.answered("2"))
        try fixture.complete(bridge, turn: "t1")
        #expect(fixture.requests("turn/start").count == 2)
        #expect(try fixture.inputText(fixture.params("turn/start")) == ["second"])
        #expect(!fixture.answered("2"))
        try fixture.begin(bridge, turn: "t2")
        #expect(fixture.response("2")?["success"] as? Bool == true)
        #expect(fixture.events("agent_start").count == 2)
        #expect(fixture.events("agent_settled").count == 1)
    }

    @Test func aSteerThatLostItsTurnGoesOnceAsAnOrdinaryMessage() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try fixture.send(bridge, "first", id: "1")
        try fixture.begin(bridge, turn: "t1")
        try fixture.read(bridge, turn: "t1")
        try fixture.send(bridge, "nudge", id: "2", behavior: "steer")
        #expect(try fixture.params("turn/steer")["expectedTurnId"] as? String == "t1")
        try fixture.refuse(bridge, "turn/steer", "no active turn to steer")
        #expect(fixture.requests("turn/start").count == 1)
        try fixture.complete(bridge, turn: "t1")
        #expect(try fixture.inputText(fixture.params("turn/start")) == ["nudge"])
        try fixture.begin(bridge, turn: "t2")
        #expect(fixture.response("2")?["success"] as? Bool == true)
    }

    /// It stays the host's steer, by the host's own words, so the thread keeps its pictures and where it came from.
    @Test func aRefusedSteerStillHeldGoesBackAsASteer() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try fixture.send(bridge, "first", id: "1")
        try fixture.begin(bridge, turn: "t1")
        try bridge.receiveHost(["type": "prompt", "id": "2", "message": "look", "streamingBehavior": "steer",
                                "images": [["type": "image", "mimeType": "image/png", "data": "AA=="]]])
        try fixture.refuse(bridge, "turn/steer", "cannot steer a review turn")
        try fixture.send(bridge, "later", id: "3")
        let back = try fixture.clear(bridge)
        #expect(back.steering == ["look"])
        #expect(back.followUp == ["later"])
        try fixture.complete(bridge, turn: "t1")
        #expect(fixture.requests("turn/start").count == 1)
    }

    /// Sent now, it would start the turn the person just stopped.
    @Test func aSteerRefusedByAStopStartsNothing() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try fixture.send(bridge, "first", id: "1")
        try fixture.begin(bridge, turn: "t1")
        try fixture.send(bridge, "nudge", id: "2", behavior: "steer")
        try bridge.receiveHost(["type": "abort", "id": "stop"])
        try fixture.refuse(bridge, "turn/steer", "no active turn to steer")
        #expect(fixture.response("2")?["success"] as? Bool == false)
        try fixture.complete(bridge, turn: "t1", status: "interrupted")
        #expect(fixture.requests("turn/start").count == 1)
    }

    @Test func aSteerIsCodexsOnlyOnceItIsRead() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try fixture.send(bridge, "first", id: "1")
        try fixture.begin(bridge, turn: "t1")
        try fixture.read(bridge, turn: "t1")
        try fixture.send(bridge, "nudge", id: "2", behavior: "steer")
        #expect(fixture.queues.isEmpty)
        try fixture.answer(bridge, "turn/steer", ["turnId": "t1"])
        let named = try #require(fixture.host.firstIndex { $0["type"] as? String == "queue_update" })
        let answered = try #require(fixture.host.firstIndex { $0["id"] as? String == "2" })
        #expect(named < answered, "an answer first would read as already taken")
        #expect(fixture.queues == [["nudge"]])
        #expect(try fixture.clear(bridge).steering.isEmpty, "the running turn may still read it")
        try fixture.read(bridge, turn: "t1", by: "turn/steer")
        #expect(fixture.queues == [["nudge"], []])
        #expect(fixture.said == ["first", "nudge"])
        try fixture.complete(bridge, turn: "t1")
        #expect(try fixture.clear(bridge).steering.isEmpty)
        #expect(fixture.queues.count == 2)
    }

    @Test(arguments: ["interrupted", "failed", "completed", "disconnected", "answeredLate"])
    func aSteerItsTurnNeverReadGoesBackOnce(_ end: String) throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try fixture.send(bridge, "first", id: "1")
        try fixture.begin(bridge, turn: "t1")
        try fixture.read(bridge, turn: "t1")
        try bridge.receiveHost(["type": "set_instructions", "id": "i", "text": "board", "section": "design"])
        try bridge.receiveHost(["type": "custom_message", "id": "r", "content": "a report", "deliverAs": "context"])
        try fixture.send(bridge, "nudge", id: "2", behavior: "steer")
        let sent = try fixture.inputText(fixture.params("turn/steer"))
        #expect(sent.count == 3)
        if end == "answeredLate" {
            try fixture.complete(bridge, turn: "t1", status: "interrupted")
            #expect(try fixture.clear(bridge).steering.isEmpty, "Codex has not said it took it")
            try fixture.answer(bridge, "turn/steer", ["turnId": "t1"])
        } else {
            try fixture.answer(bridge, "turn/steer", ["turnId": "t1"])
            if end == "disconnected" { try bridge.disconnected("gone") } else { try fixture.complete(bridge, turn: "t1", status: end) }
        }
        #expect(fixture.queues == [["nudge"]])
        #expect(try fixture.clear(bridge).steering == ["nudge"])
        #expect(fixture.queues == [["nudge"], []])
        #expect(try fixture.clear(bridge).steering.isEmpty)
        #expect(fixture.said == ["first"])
        guard end != "disconnected" else { return }
        try fixture.send(bridge, "nudge", id: "3")
        #expect(try fixture.inputText(fixture.params("turn/start")) == sent, "its instructions and report go with the next one")
    }

    /// The host knows a steer by the text its user message carries, which has the skill written in.
    @Test func aSteersSkillIsNamedAsItsMessageCarriesIt() throws {
        let fixture = Fixture()
        let roots = fixture.directory.appendingPathComponent("skills", isDirectory: true)
        let skill = roots.appendingPathComponent("tidy", isDirectory: true)
        try FileManager.default.createDirectory(at: skill, withIntermediateDirectories: true)
        try Data("---\nname: tidy\ndescription: Tidies\n---\nSweep first.\n".utf8).write(to: skill.appendingPathComponent("SKILL.md"))
        let bridge = try fixture.open(["SHEPHERD_CODEX_SKILLS": String(decoding: JSONEncoder().encode([roots.path]), as: UTF8.self)])
        try fixture.send(bridge, "first", id: "1")
        try fixture.begin(bridge, turn: "t1")
        try fixture.read(bridge, turn: "t1")
        try fixture.send(bridge, "$tidy the docs", id: "2", behavior: "steer")
        try fixture.answer(bridge, "turn/steer", ["turnId": "t1"])
        let named = try #require(fixture.queues.last?.first)
        #expect(named.contains("Sweep first."))
        try fixture.read(bridge, turn: "t1", by: "turn/steer")
        #expect(fixture.said.last == named)
    }

    private static let unread = "[An earlier message from the person, which Codex did not receive]\n"

    /// Codex records an opening message only once the turn gets that far. The thread keeps it either way, and one Codex
    /// never recorded goes with the next.
    @Test(arguments: ["failed", "interrupted", "disconnected", "aheadOfItsAnswer"])
    func theOpeningMessageIsKeptWhenCodexNeverRecordsIt(_ end: String) throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try bridge.receiveHost(["type": "set_instructions", "id": "i", "text": "board", "section": "design"])
        try bridge.receiveHost(["type": "prompt", "id": "1", "message": "first",
                                "images": [["type": "image", "mimeType": "image/png", "data": "AA=="]]])
        if end == "aheadOfItsAnswer" {
            try bridge.receiveServer(["method": "turn/started", "params": ["threadId": "native", "turn": ["id": "t1"]] as CodexFrame])
            try fixture.complete(bridge, turn: "t1", status: "failed", info: "serverOverloaded")
            try fixture.begin(bridge, turn: "t1")
        } else {
            try fixture.begin(bridge, turn: "t1")
            if end == "disconnected" {
                try bridge.disconnected("gone")
            } else {
                try fixture.complete(bridge, turn: "t1", status: end, info: end == "failed" ? "serverOverloaded" : nil)
            }
        }
        #expect(fixture.said == ["first"])
        #expect(fixture.messages.map { $0["role"] as? String } == ["user", "assistant"])
        #expect((fixture.messages.first?["content"] as? [CodexFrame])?.count == 2)
        let message = try #require(fixture.host.firstIndex { $0["type"] as? String == "message_start" })
        let over = try #require(fixture.host.firstIndex { $0["type"] as? String == "agent_end" })
        #expect(message < over)
        #expect(fixture.response("1")?["success"] as? Bool == true)
        try bridge.receiveHost(["type": "get_messages", "id": "m"])
        let saved = (fixture.response("m")?["data"] as? CodexFrame)?["messages"] as? [CodexFrame]
        #expect(saved?.count == 2)
        guard end != "disconnected" else { return }
        try fixture.send(bridge, "again", id: "2")
        #expect(try fixture.input() == ["[Shepherd instructions for this thread]\nboard", Self.unread + "first",
                                        "data:image/png;base64,AA==", "again"])
        try fixture.begin(bridge, turn: "t2")
        try fixture.read(bridge, turn: "t2")
        try fixture.complete(bridge, turn: "t2")
        try fixture.send(bridge, "more", id: "3")
        #expect(try fixture.input() == ["more"])
        #expect(fixture.said == ["first", "again"])
    }

    /// Kept across processes until a message that carries it is read, and then never sent again.
    @Test func aMessageCodexNeverRecordedIsDeliveredOnceAfterAResume() throws {
        let fixture = Fixture()
        try fixture.lose(try fixture.open())
        let lost = [Self.unread + "first", "data:image/png;base64,AA=="]

        let second = try fixture.resume()
        try fixture.send(second, "again", id: "1")
        #expect(try fixture.input() == lost + ["again"])
        try fixture.begin(second, turn: "t1")
        try fixture.send(second, "nudge", id: "s", behavior: "steer")
        #expect(try fixture.inputText(fixture.params("turn/steer")) == ["nudge"], "the opening message has it")
        try second.disconnected("gone")

        let third = try fixture.resume()
        try fixture.send(third, "still there?", id: "2")
        #expect(try fixture.input() == lost + [Self.unread + "again", "still there?"])
        try fixture.begin(third, turn: "t2")
        try fixture.read(third, turn: "t2")
        try third.disconnected("gone")

        let fourth = try fixture.resume()
        try fixture.send(fourth, "go on", id: "3")
        #expect(try fixture.input() == ["go on"])
    }

    /// The conversation a new Codex thread is given has it already.
    @Test func aMessageCodexNeverRecordedIsNotRepeatedAfterAWholeHandover() throws {
        let fixture = Fixture()
        try fixture.lose(try fixture.open())
        let bridge = try fixture.bridge()
        try fixture.greet(bridge)
        try fixture.refuse(bridge, "thread/resume", "no rollout found for thread id native")
        try fixture.answer(bridge, "thread/start", Fixture.opened("second"))
        try fixture.answer(bridge, "thread/inject_items", [:])
        #expect(handovers(fixture).last?.components(separatedBy: "first").count == 2)
        try fixture.send(bridge, "again", id: "1")
        #expect(try fixture.input() == ["again"])
    }

    /// Another harness answered it since, so Codex reads it before that and not as something still to do.
    @Test func aMessageCodexNeverRecordedComesBeforeWhatWasSaidElsewhere() throws {
        let fixture = Fixture()
        try fixture.lose(try fixture.open())
        let file = fixture.directory.appendingPathComponent("later.json")
        try Data(#"{"version":1,"messages":[{"role":"assistant","content":[{"type":"text","text":"from elsewhere"}],"timestamp":3000000000000}]}"#.utf8)
            .write(to: file)
        let bridge = try fixture.resume(["SHEPHERD_CODEX_SEED": file.path])
        try fixture.answer(bridge, "thread/inject_items", [:])
        let text = try #require(handovers(fixture).last)
        #expect(text.components(separatedBy: "first").count == 2)
        let first = try #require(text.range(of: "first")), later = try #require(text.range(of: "from elsewhere"))
        #expect(first.lowerBound < later.lowerBound)
        try fixture.send(bridge, "again", id: "1")
        #expect(try fixture.input() == ["again"])
    }

    /// A report is in the thread already, and never as the person's words.
    @Test func aReportCodexNeverRecordedGoesWithTheNextMessage() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try bridge.receiveHost(["type": "custom_message", "id": "r", "content": "a report", "triggerTurn": true])
        let report = try fixture.inputText(fixture.params("turn/start"))
        try fixture.begin(bridge, turn: "t1")
        try fixture.complete(bridge, turn: "t1", status: "failed", info: "serverOverloaded")
        #expect(fixture.said.isEmpty)
        try fixture.send(bridge, "go", id: "1")
        #expect(try fixture.inputText(fixture.params("turn/start")) == report + ["go"])
    }

    /// Codex keeps an interrupted turn's command running; one an earlier turn left in the background is not this Stop's.
    @Test func stopEndsTheTurnsOwnCommands() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        func run(_ id: String, _ process: String, turn: String) throws {
            try fixture.item(bridge, "item/started", turn: turn, ["type": "commandExecution", "id": id, "command": "serve",
                                                                  "processId": process, "status": "inProgress"])
        }
        try fixture.send(bridge, "serve", id: "1")
        try fixture.begin(bridge, turn: "t1")
        try run("a", "11", turn: "t1")
        try fixture.complete(bridge, turn: "t1")
        #expect(fixture.requests("thread/backgroundTerminals/terminate").isEmpty)
        #expect(fixture.events("tool_execution_end").last?["isError"] as? Bool == false)

        try fixture.send(bridge, "build", id: "2")
        try fixture.begin(bridge, turn: "t2")
        try run("b", "22", turn: "t2")
        try run("c", "33", turn: "t2")
        try fixture.item(bridge, "item/completed", turn: "t2", ["type": "commandExecution", "id": "c", "command": "serve",
                                                                "processId": "33", "status": "completed", "exitCode": 0])
        try bridge.receiveHost(["type": "abort", "id": "stop"])
        try fixture.complete(bridge, turn: "t2", status: "interrupted")
        #expect(fixture.requests("thread/backgroundTerminals/terminate").count == 1)
        let ended = try fixture.params("thread/backgroundTerminals/terminate")
        #expect(ended["threadId"] as? String == "native" && ended["processId"] as? String == "22")
        #expect(fixture.events("tool_execution_end").last?["isError"] as? Bool == true)
        try fixture.refuse(bridge, "thread/backgroundTerminals/terminate", "no")
        #expect((fixture.messages.last?["content"] as? String)?.contains("may still be running") == true)
    }

    @Test func anUnconfirmedSteerIsReportedAndNeverResent() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try fixture.send(bridge, "first", id: "1")
        try fixture.begin(bridge, turn: "t1")
        try fixture.send(bridge, "nudge", id: "2", behavior: "steer")
        fixture.time += CodexBridge.quickLimit
        try bridge.tick()
        #expect(fixture.response("2")?["success"] as? Bool == false)
        try fixture.complete(bridge, turn: "t1")
        #expect(fixture.requests("turn/start").count == 1)
        #expect(fixture.requests("turn/steer").count == 1)
    }

    @Test func stopBeforeTheTurnHasAnIdInterruptsItWhenItDoes() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try fixture.send(bridge, "first", id: "1")
        try bridge.receiveHost(["type": "abort", "id": "stop"])
        #expect(fixture.requests("turn/interrupt").isEmpty)
        try fixture.begin(bridge, turn: "t1")
        #expect(try fixture.params("turn/interrupt")["turnId"] as? String == "t1")
        try fixture.refuse(bridge, "turn/interrupt", "no active turn to interrupt")
        #expect(fixture.response("stop")?["success"] as? Bool == true)
    }

    @Test func stopWithNoTurnIsDone() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try bridge.receiveHost(["type": "abort", "id": "stop"])
        #expect(fixture.response("stop")?["success"] as? Bool == true)
        #expect(fixture.requests("turn/interrupt").isEmpty)
    }

    @Test func clearQueueGivesBackWhatIsHeldOnce() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try fixture.send(bridge, "first", id: "1")
        try fixture.send(bridge, "later", id: "2")
        try fixture.send(bridge, "now", id: "3", behavior: "steer")
        for id in ["a", "b"] { try bridge.receiveHost(["type": "clear_queue", "id": id]) }
        let first = try #require(fixture.response("a")?["data"] as? CodexFrame)
        #expect(first["followUp"] as? [String] == ["later"])
        #expect(first["steering"] as? [String] == ["now"])
        #expect((fixture.response("b")?["data"] as? CodexFrame)?["followUp"] as? [String] == [])
    }

    @Test func aThreadThatWasNeverWrittenIsReplacedQuietly() throws {
        let fixture = Fixture()
        _ = try fixture.open()
        let bridge = try fixture.bridge()
        try fixture.greet(bridge)
        fixture.host.removeAll()
        try fixture.refuse(bridge, "thread/resume", "no rollout found for thread id native")
        try fixture.answer(bridge, "thread/start", Fixture.opened("second"))
        #expect(fixture.requests("thread/inject_items").isEmpty)
        #expect(fixture.messages.isEmpty)
        #expect(bridge.threadID == "second")
    }

    @Test func aResumeWaitsForTheOldProcessThenSaysSo() throws {
        let fixture = Fixture()
        _ = try fixture.open()
        let bridge = try fixture.bridge()
        try fixture.greet(bridge)
        try fixture.refuse(bridge, "thread/resume", "thread native already has an active writer")
        fixture.time += 0.25
        try bridge.tick()
        #expect(fixture.requests("thread/resume").count == 2)
        fixture.time += CodexBridge.writerWait
        #expect(throws: CodexFailure.self) {
            try fixture.refuse(bridge, "thread/resume", "thread native already has an active writer")
        }
    }

    private func seed(_ fixture: Fixture) throws -> [String: String] {
        try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: true)
        let file = fixture.directory.appendingPathComponent("seed.json")
        try Data(#"{"version":1,"messages":[{"role":"user","content":[{"type":"text","text":"pick a day"}],"timestamp":1}]}"#.utf8)
            .write(to: file)
        return ["SHEPHERD_CODEX_SEED": file.path]
    }

    private func handovers(_ fixture: Fixture) -> [String] {
        fixture.requests("thread/inject_items").compactMap {
            (((($0["params"] as? CodexFrame)?["items"] as? [CodexFrame])?.first?["content"] as? [CodexFrame])?.first?["text"]) as? String
        }
    }

    /// A crash before the thread answers, and one after it took the conversation but before it said so.
    @Test(arguments: [false, true]) func aHandoverArrivesExactlyOnce(afterStart: Bool) throws {
        let fixture = Fixture()
        let env = try seed(fixture)
        let first = try fixture.bridge(env)
        try fixture.greet(first)
        if afterStart { try fixture.answer(first, "thread/start", Fixture.opened("lost")) }

        let second = try fixture.bridge(env)
        try fixture.greet(second)
        try fixture.answer(second, "thread/start", Fixture.opened("native"))
        try fixture.answer(second, "thread/inject_items", [:])
        let text = try #require(handovers(fixture).last)
        #expect(text.components(separatedBy: "pick a day").count == 2)
        #expect(second.threadID == "native")

        let count = handovers(fixture).count
        let third = try fixture.bridge(env)
        try fixture.greet(third)
        try fixture.answer(third, "thread/resume", Fixture.opened("native"))
        #expect(handovers(fixture).count == count)
    }

    @Test func deliveredDigestStillFitsWhenCodexLosesTheNativeThread() throws {
        let fixture = Fixture()
        let env = try seed(fixture)
        let file = URL(fileURLWithPath: try #require(env["SHEPHERD_CODEX_SEED"]))
        let long = "Decision: SQLite " + String(repeating: "logs ", count: 4000)
        let data = try JSONSerialization.data(withJSONObject: ["messages": [["role": "user", "content": long]]])
        let sizes = HarnessHistory.handoverSizes(seed: data, held: nil)
        let transfer = HarnessHistory.Transfer.choose(sizes: sizes, waiting: (0, false, false), limit: 6000)
        #expect(transfer == .digest(5744))
        try transfer.prepare(data).write(to: file)
        let first = try fixture.open(env)
        try fixture.answer(first, "thread/inject_items", [:])
        let archive = fixture.directory.appendingPathComponent("sessions/thread.harness-transcript")
        let before = try Data(contentsOf: archive)
        #expect(String(decoding: before, as: UTF8.self).contains(long))
        let next = try fixture.bridge()
        try fixture.greet(next)
        try fixture.refuse(next, "thread/resume", "no rollout found for thread id native")
        try fixture.answer(next, "thread/start", Fixture.opened("new"))
        let quotes = handovers(fixture)
        #expect(quotes.count == 2)
        #expect(quotes.allSatisfy { $0.contains("Local excerpts") && $0.contains("SQLite") && $0.utf8.count <= 6000 })
        try fixture.answer(next, "thread/inject_items", [:])
        #expect(try Data(contentsOf: archive).starts(with: before))
    }

    @Test(arguments: [false, true])
    func unreadOpeningsStayIntactWhenHistoryIsRepacked(refusal: Bool) throws {
        let fixture = Fixture()
        let first = try fixture.open()
        let opening = "keep-this-" + String(repeating: "x", count: 2990)
        try first.receiveHost(["type": "prompt", "id": "unseen", "message": opening,
                               "images": [["type": "image", "mimeType": "image/png", "data": "AA=="]]])
        try fixture.begin(first, turn: "lost")
        try first.disconnected("gone")
        let history = try CodexConversation(home: fixture.directory, session: "thread", seed: nil)
        let held = try Data(contentsOf: history.transcript.file)
        let later = "later:" + String(repeating: "z", count: refusal ? 1800 : 2994)
        let row: CodexFrame = ["role": "assistant", "content": later, "timestamp": 3_000_000_000_000.0]
        let data = try JSONSerialization.data(withJSONObject: ["messages": [row]])
        let sizes = HarnessHistory.handoverSizes(seed: data, held: held)
        let harness = CodexHarness(home: fixture.directory)
        let waiting = harness.pendingHandover(sessionID: "thread")
        #expect(waiting.bytes > 3000)
        let transfer = HarnessHistory.Transfer.choose(sizes: sizes, waiting: waiting, limit: 6000)
        #expect(transfer == (refusal ? .delta(5744) : .whole(5744)))
        let env = try seed(fixture)
        let file = URL(fileURLWithPath: try #require(env["SHEPHERD_CODEX_SEED"]))
        try transfer.prepare(data).write(to: file)
        let bridge = try fixture.bridge(env)
        try fixture.greet(bridge)
        try fixture.answer(bridge, refusal ? "thread/resume" : "thread/start", Fixture.opened("native"))
        if refusal {
            try fixture.refuse(bridge, "thread/inject_items", "too long", data: ["codexErrorInfo": "contextWindowExceeded"])
            try fixture.answer(bridge, "thread/start", Fixture.opened("fresh"))
            let quotes = handovers(fixture)
            #expect(quotes.count == 2)
            let firstQuote = try #require(quotes.first)
            let retry = try #require(quotes.last)
            #expect(retry.utf8.count < firstQuote.utf8.count && retry.contains("Local excerpts"))
        }
        let quote = try #require(handovers(fixture).last)
        #expect(quote.components(separatedBy: opening).count == 2)
        let earlier = try #require(quote.range(of: opening))
        let following = try #require(quote.range(of: "later:"))
        #expect(earlier.lowerBound < following.lowerBound)
        let items = try #require(try fixture.params("thread/inject_items")["items"] as? [CodexFrame])
        let content = try #require(items.first?["content"] as? [CodexFrame])
        #expect(content.compactMap { $0["image_url"] as? String } == ["data:image/png;base64,AA=="])
        let attachments = try history.binding.attachmentBytes
        #expect(quote.utf8.count + attachments <= 6000)
        try fixture.answer(bridge, "thread/inject_items", [:])
        try fixture.send(bridge, "continue", id: "next")
        #expect(try fixture.input() == ["continue"])
        let saved = try CodexConversation(home: fixture.directory, session: "thread", seed: nil)
        #expect(saved.binding.unread == nil && saved.binding.pending == nil)
        let archive = try Data(contentsOf: history.transcript.file)
        #expect(archive.starts(with: held) && String(decoding: archive, as: UTF8.self).contains(later))
    }

    @Test(arguments: [false, true], [false, true])
    func unreadOpeningsSurviveInterveningCompactionAndRejection(reject: Bool, loseBinding: Bool) throws {
        let fixture = Fixture()
        try fixture.lose(try fixture.open())
        let history = try CodexConversation(home: fixture.directory, session: "thread", seed: nil)
        try history.transcript.append(["role": "compactionSummary", "summary": "compact-history",
                                       "keptMessages": 0, "timestamp": 2_000_000_000_001.0])
        fixture.time.addTimeInterval(1) // The next opening follows the summary on the archive clock.
        let resumed = try fixture.resume()
        try resumed.receiveHost(["type": "prompt", "id": "another", "message": "second-unread",
                                 "images": [["type": "image", "mimeType": "image/png", "data": "AQ=="]]])
        try fixture.begin(resumed, turn: "another")
        try resumed.disconnected("gone")
        let archive = try Data(contentsOf: history.transcript.file)
        let rows = try archive.split(separator: 10).map { try #require(try JSONSerialization.jsonObject(with: $0) as? CodexFrame) }
        let tail: CodexFrame = ["role": "assistant", "content": "later-history " + String(repeating: "z", count: 3000),
                                "timestamp": 3_000_000_000_000.0]
        let data = try JSONSerialization.data(withJSONObject: ["messages": rows + [tail]])
        let env = try seed(fixture)
        let file = URL(fileURLWithPath: try #require(env["SHEPHERD_CODEX_SEED"]))
        let sizes = HarnessHistory.handoverSizes(seed: data, held: archive)
        let tailSize = try JSONSerialization.data(withJSONObject: [tail]).count
        #expect(sizes.new == tailSize)
        if loseBinding {
            let harness = CodexHarness(home: fixture.directory)
            let before = harness.pendingHandover(sessionID: "thread")
            try FileManager.default.removeItem(at: history.transcript.directory.appendingPathComponent("thread.codex.json"))
            let restored = harness.pendingHandover(sessionID: "thread")
            #expect(restored.startsOver && restored.bytes == before.bytes && restored.bytes > 0)
        }
        let transfer: HarnessHistory.Transfer = reject ? .delta(5744) : .whole(5744)
        try transfer.prepare(data).write(to: file)
        let bridge = try fixture.bridge(env)
        try fixture.greet(bridge)
        try fixture.answer(bridge, reject && !loseBinding ? "thread/resume" : "thread/start", Fixture.opened("native"))
        if reject {
            let original = try #require(handovers(fixture).last)
            try fixture.refuse(bridge, "thread/inject_items", "too long", data: ["codexErrorInfo": "contextWindowExceeded"])
            try fixture.answer(bridge, "thread/start", Fixture.opened("new"))
            let retry = try #require(handovers(fixture).last)
            #expect(retry.utf8.count < original.utf8.count)
        }
        let quote = try #require(handovers(fixture).last)
        let parts = ["first", "compact-history", "second-unread", "later-history"]
        let offsets = try parts.map { part in
            #expect(quote.components(separatedBy: part).count == 2)
            return try #require(quote.range(of: part)).lowerBound
        }
        #expect(offsets == offsets.sorted() && quote.utf8.count < 6000)
        let items = try #require(try fixture.params("thread/inject_items")["items"] as? [CodexFrame])
        let content = try #require(items.first?["content"] as? [CodexFrame])
        #expect(content.compactMap { $0["image_url"] as? String } == ["data:image/png;base64,AA==", "data:image/png;base64,AQ=="])
        try fixture.answer(bridge, "thread/inject_items", [:])
        try fixture.send(bridge, "continue", id: "next")
        #expect(try fixture.input() == ["continue"])
        #expect(try Data(contentsOf: history.transcript.file).starts(with: archive))
    }

    @Test(arguments: [false, true])
    func interruptedUnreadAppendRepairsOnlyTheStagedRow(alreadyAppended: Bool) throws {
        let fixture = Fixture()
        let first = try fixture.open()
        fixture.failUserStart = true // real host sink, after journal write and before transcript append
        #expect(throws: Fixture.Interrupted.self) { try fixture.lose(first) }
        fixture.failUserStart = false
        let archive = first.conversation.transcript
        #expect(archive.lines.isEmpty)
        let queue = archive.directory.appendingPathComponent("thread.codex.unread.json")
        let staged = try Data(contentsOf: queue)
        let binding = archive.directory.appendingPathComponent("thread.codex.json")
        let original = try Data(contentsOf: binding)
        if alreadyAppended {
            _ = try fixture.bridge()
            // Recreate interruption after the append, before either commit write.
            try original.write(to: binding)
            try staged.write(to: queue)
        }
        let restored = try fixture.resume()
        let lines = restored.conversation.transcript.lines
        #expect(lines.count == 1)
        let row = try #require(try JSONSerialization.jsonObject(with: lines[0]) as? CodexFrame)
        let opening = try #require(restored.conversation.binding.unread?.first)
        #expect(opening.matches(row) && opening.archiveID != nil && opening.text == "first")
        #expect(opening.images == [.init(mimeType: "image/png", data: "AA==")])
        #expect(handovers(fixture).isEmpty && fixture.requests("turn/start").count == 1)
        try fixture.send(restored, "next", id: "2")
        #expect(try fixture.input() == [Self.unread + "first", "data:image/png;base64,AA==", "next"])
        try fixture.begin(restored, turn: "second")
        try fixture.read(restored, turn: "second")
        let reopened = try fixture.resume()
        #expect(reopened.conversation.binding.unread == nil)
        #expect(reopened.conversation.transcript.lines.filter { $0 == lines[0] }.count == 1)
    }

    @Test func legacyMigrationRejectsExtraOrReorderedContentWithoutWrites() throws {
        let text = ["type": "text", "text": "early"]
        let image = ["type": "image", "mimeType": "image/png", "data": "AA=="]
        let other = ["type": "text", "text": "also important"]
        for blocks in [[text, other, image], [text, image, other], [image, text],
                       [text, ["type": "audio"], image], [text, image, image],
                       [["type": "unknown", "text": "early"], image]] {
            let fixture = Fixture()
            let archive = try AdapterTranscript(home: fixture.directory, session: "thread")
            try archive.save()
            try archive.append(["role": "user", "content": blocks])
            let before = try Data(contentsOf: archive.file)
            let binding = archive.directory.appendingPathComponent("thread.codex.json")
            let legacy = Data(#"{"threadID":"old","unread":[{"id":"original","text":"early","images":[{"mimeType":"image/png","data":"AA=="}]}]}"#.utf8)
            try legacy.write(to: binding)
            #expect(throws: CodexFailure.self) { _ = try fixture.bridge() }
            #expect(try Data(contentsOf: archive.file) == before)
            #expect(try Data(contentsOf: binding) == legacy)
            #expect(!FileManager.default.fileExists(atPath: archive.directory.appendingPathComponent("thread.codex.unread.json").path))
            #expect(fixture.server.isEmpty)
        }
    }

    @Test func legacyUnreadMigratesBeforeBindingLossAndStaysConsumed() throws {
        let fixture = Fixture()
        let transcript = try AdapterTranscript(home: fixture.directory, session: "thread")
        try transcript.save()
        try transcript.append(["role": "user", "content": [
            ["type": "text", "text": "early"],
            ["type": "image", "mimeType": "image/png", "data": "AA=="]
        ]])
        let binding = transcript.directory.appendingPathComponent("thread.codex.json")
        let legacy = #"{"threadID":"old","unread":[{"id":"original","text":"early","images":[{"mimeType":"image/png","data":"AA=="}]}]}"#
        try Data(legacy.utf8).write(to: binding)
        let saved = try CodexConversation(home: fixture.directory, session: "thread", seed: nil)
        #expect(saved.binding.unread?.first?.id == "original")
        try FileManager.default.removeItem(at: binding)
        let bridge = try fixture.open()
        let items = try #require(try fixture.params("thread/inject_items")["items"] as? [CodexFrame])
        let content = try #require(items.first?["content"] as? [CodexFrame])
        #expect(content.last?["image_url"] as? String == "data:image/png;base64,AA==")
        let id = try #require(fixture.requests("thread/inject_items").last?["id"] as? Int)
        let receipt = Data(#"{"jsonrpc":"2.0","id":\#(id),"result":{}}"#.utf8)
        try bridge.receiveServerLine(receipt)
        try FileManager.default.removeItem(at: binding)
        let restored = try CodexConversation(home: fixture.directory, session: "thread", seed: nil)
        #expect(restored.binding.unread == nil)
    }

    @Test func unreadRecoveryRequiresTheOriginalArchiveIdentity() throws {
        let fixture = Fixture()
        try fixture.lose(try fixture.open())
        let directory = fixture.directory.appendingPathComponent("sessions")
        let binding = directory.appendingPathComponent("thread.codex.json")
        let queue = directory.appendingPathComponent("thread.codex.unread.json")
        let transcript = directory.appendingPathComponent("thread.harness-transcript")
        let saved = try Data(contentsOf: queue)
        try FileManager.default.removeItem(at: binding)
        let rows = try Data(contentsOf: transcript).split(separator: 10)
        var copied = try #require(try JSONSerialization.jsonObject(with: rows[0]) as? CodexFrame)
        copied["codexOpeningID"] = "another"
        let changed = try JSONSerialization.data(withJSONObject: copied) + Data([10])
        try changed.write(to: transcript)
        #expect(throws: CodexFailure.self) { _ = try fixture.bridge() }
        #expect(try Data(contentsOf: queue) == saved)
        #expect(try Data(contentsOf: transcript) == changed)
        #expect(!FileManager.default.fileExists(atPath: binding.path))
    }

    @Test func injectionReceiptsUseStrictJSONTypesAndFenceAmbiguousDelivery() throws {
        let invalid = [
            #"{"id":false,"id":ID,"result":{}}"#,
            #"{"id":ID,"i\u0064":ID,"result":{}}"#,
            #"{"id":ID,"result":null,"result":{}}"#,
            #"{"id":ID,"result":{},"res\u0075lt" : false}"#,
            #"{"id":ID,"error":{"code":false,"code":-32600,"message":"no","data":{"codexErrorInfo":"contextWindowExceeded"}}}"#,
            #"{"id":ID,"error":{"code":-32600,"c\u006fde":-32600,"message":"no","data":{"codexErrorInfo":"contextWindowExceeded"}}}"#,
            #"{"id":ID,"error":{"code":-32600,"message":"no","data":{"codexErrorInfo":"other","codexErrorInfo":"contextWindowExceeded"}}}"#,
            #"{"id":ID,"method":false,"result":{}}"#,
            #"{"id":ID,"method":"unexpected","result":{}}"#,
            #"{"id":ID,"params":{},"result":{}}"#,
            #"{"id":ID,"jsonrpc":false,"result":{}}"#,
            #"{"id":ID,"result":{},"error":null}"#,
            #"{"id":ID.0,"result":{}}"#, #"{"id":ID.5,"result":{}}"#,
            #"{"id":"ID","result":{}}"#, #"{"id":true,"result":{}}"#, #"{"id":false,"result":{}}"#,
            #"{"id":ID,"error":{"code":false,"message":"no","data":{"codexErrorInfo":"contextWindowExceeded"}}}"#,
            #"{"id":ID,"error":{"code":-32600.0,"message":"no","data":{"codexErrorInfo":"contextWindowExceeded"}}}"#,
            #"{"id":ID,"error":{"code":-32600.1,"message":"no","data":{"codexErrorInfo":"contextWindowExceeded"}}}"#,
            #"{"id":ID,"error":{"code":-32600,"message":"no","data":{"codexErrorInfo":"contextWindowExceeded","accepted":true}}}"#
        ]
        for json in invalid {
            let fixture = Fixture()
            try fixture.lose(try fixture.open())
            let file = fixture.directory.appendingPathComponent("later.json")
            let row: CodexFrame = ["role": "assistant", "content": String(repeating: "z", count: 5000),
                                   "timestamp": 3_000_000_000_000.0]
            try JSONSerialization.data(withJSONObject: ["messages": [row]]).write(to: file)
            let env = ["SHEPHERD_CODEX_SEED": file.path]
            let bridge = try fixture.resume(env)
            let id = try #require(fixture.requests("thread/inject_items").last?["id"] as? Int)
            let data = Data(json.replacingOccurrences(of: "ID", with: String(id)).utf8)
            let queue = fixture.directory.appendingPathComponent("sessions/thread.codex.unread.json")
            let before = try Data(contentsOf: queue)
            #expect(throws: CodexFailure.self) { try bridge.receiveServerLine(data) }
            try bridge.receiveServer(["id": id, "result": [:]])
            try FileManager.default.removeItem(at: fixture.directory.appendingPathComponent("sessions/thread.codex.json"))
            #expect(throws: CodexFailure.self) { _ = try fixture.bridge(env) }
            #expect(try Data(contentsOf: queue) == before)
            #expect(handovers(fixture).count == 1 && fixture.requests("thread/start").count == 1)
        }
    }

    @Test func onlyAnExplicitInjectionReceiptConsumesPendingAndUnread() throws {
        let refusal: CodexFrame = ["code": -32600, "message": "too long", "data": ["codexErrorInfo": "contextWindowExceeded"]]
        let replies: [CodexFrame] = [[:], ["result": NSNull()], ["result": false], ["result": "ok"],
                                     ["result": ["accepted": false]], ["result": [:], "error": refusal],
                                     ["result": [:], "error": "failed"], ["error": ["data": ["codexErrorInfo": "contextWindowExceeded"]]],
                                     ["error": ["code": -32603, "message": "uncertain"]]]
        for var reply in replies {
            let fixture = Fixture()
            try fixture.lose(try fixture.open())
            let file = fixture.directory.appendingPathComponent("later.json")
            let row: CodexFrame = ["role": "assistant", "content": "later " + String(repeating: "z", count: 3000),
                                   "timestamp": 3_000_000_000_000.0]
            try JSONSerialization.data(withJSONObject: ["messages": [row]]).write(to: file)
            let bridge = try fixture.resume(["SHEPHERD_CODEX_SEED": file.path])
            let id = try #require(fixture.requests("thread/inject_items").last?["id"] as? Int)
            reply["id"] = id
            let before = try CodexConversation(home: fixture.directory, session: "thread", seed: nil).binding
            #expect(before.pending != nil && before.unread?.first?.text == "first" && before.injecting == true)
            #expect(throws: CodexFailure.self) { try bridge.receiveServer(reply) }
            // A late duplicate cannot change the outcome or trigger a new injection.
            try bridge.receiveServer(["id": id, "result": [:]])
            let after = try CodexConversation(home: fixture.directory, session: "thread", seed: nil).binding
            #expect(after == before)
            #expect(handovers(fixture).count == 1 && fixture.requests("thread/start").count == 1)
            #expect(CodexHarness(home: fixture.directory).pendingHandover(sessionID: "thread").startsOver)
        }
    }

    @Test(arguments: ["beforeWrite", "missingFile", "tornPrefix", "missingNewline", "afterAppend"])
    func crashRecoveryRepairsMissingNewlineAndTornAppendWithoutCorruptingNextLine(_ stage: String) throws {
        let fixture = Fixture()
        let first = try fixture.open()
        if stage != "missingFile" {
            // Write a prior complete line first so EOF recovery is exercised after existing history too.
            try fixture.send(first, "earlier", id: "0")
            try fixture.begin(first, turn: "t0")
            try fixture.read(first, turn: "t0")
            try fixture.complete(first, turn: "t0")
        }
        fixture.failUserStart = true
        #expect(throws: Fixture.Interrupted.self) { try fixture.lose(first) }
        fixture.failUserStart = false
        let sessions = fixture.directory.appendingPathComponent("sessions")
        let transcriptURL = sessions.appendingPathComponent("thread.harness-transcript")
        let queueURL = sessions.appendingPathComponent("thread.codex.unread.json")
        let queueJSON = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: queueURL)) as? CodexFrame)
        let appendingBase64 = try #require(queueJSON["appending"] as? String)
        let staged = try #require(Data(base64Encoded: appendingBase64))
        let priorBytes = try Data(contentsOf: transcriptURL)
        switch stage {
        case "beforeWrite":
            break
        case "missingFile":
            try FileManager.default.removeItem(at: transcriptURL)
        case "tornPrefix":
            try (priorBytes + staged.prefix(max(1, staged.count / 2))).write(to: transcriptURL)
        case "missingNewline":
            try (priorBytes + staged).write(to: transcriptURL)
        case "afterAppend":
            try (priorBytes + staged + Data([10])).write(to: transcriptURL)
        default:
            Issue.record("Unexpected stage: \(stage)")
        }

        let restored = try fixture.resume()
        let afterRecovery = try Data(contentsOf: transcriptURL)
        #expect(afterRecovery.last == 10, "recovered transcript must end with a newline")
        // Append a subsequent turn's user message and assistant reply; nothing may merge or corrupt.
        try fixture.send(restored, "follow-up", id: "2")
        #expect(try fixture.input() == [Self.unread + "first", "data:image/png;base64,AA==", "follow-up"])
        try fixture.begin(restored, turn: "t2")
        try fixture.read(restored, turn: "t2")
        try fixture.item(restored, "item/completed", turn: "t2", ["type": "agentMessage", "id": "a2", "text": "done"])
        try fixture.complete(restored, turn: "t2")

        let finalBytes = try Data(contentsOf: transcriptURL)
        #expect(finalBytes.last == 10)
        let rawLines = finalBytes.split(separator: 10, omittingEmptySubsequences: false)
        #expect(rawLines.last?.isEmpty == true)
        let parsed = try rawLines.dropLast().map { try #require(try JSONSerialization.jsonObject(with: Data($0)) as? CodexFrame) }
        let expectedCount = stage == "missingFile" ? 3 : 4
        #expect(parsed.count == expectedCount)
        let userTexts = parsed.filter { $0["role"] as? String == "user" }
            .compactMap { ($0["content"] as? [CodexFrame])?.first?["text"] as? String }
        #expect(userTexts == (stage == "missingFile" ? ["first", "follow-up"] : ["earlier", "first", "follow-up"]))
    }

    @Test func tornAppendThatDoesNotMatchStagedRowFailsClosedWithoutModifyingFiles() throws {
        let fixture = Fixture()
        let first = try fixture.open()
        fixture.failUserStart = true
        #expect(throws: Fixture.Interrupted.self) { try fixture.lose(first) }
        fixture.failUserStart = false
        let sessions = fixture.directory.appendingPathComponent("sessions")
        let transcriptURL = sessions.appendingPathComponent("thread.harness-transcript")
        let queueURL = sessions.appendingPathComponent("thread.codex.unread.json")
        let bindingURL = sessions.appendingPathComponent("thread.codex.json")
        let bogus = Data(#"{"role":"assistant","content":"unmatched"#.utf8)
        try bogus.write(to: transcriptURL)
        let savedQueue = try Data(contentsOf: queueURL)
        let savedBinding = try Data(contentsOf: bindingURL)
        #expect(throws: CodexFailure.self) { _ = try fixture.bridge() }
        #expect(try Data(contentsOf: transcriptURL) == bogus)
        #expect(try Data(contentsOf: queueURL) == savedQueue)
        #expect(try Data(contentsOf: bindingURL) == savedBinding)
    }

    @Test func interruptedAnnounceBlocksDisconnectErrorFromDisplacingStagedUnread() throws {
        let fixture = Fixture()
        let first = try fixture.open()
        try first.receiveHost(["type": "prompt", "id": "lost", "message": "first",
                               "images": [["type": "image", "mimeType": "image/png", "data": "AA=="]]])
        try fixture.begin(first, turn: "t1")
        fixture.failUserStart = true
        #expect(throws: Fixture.Interrupted.self) { try fixture.complete(first, turn: "t1", status: "failed", info: "serverOverloaded") }
        fixture.failUserStart = false
        // Mirror CodexAdapter.run catch block: disconnected runs after pump catches the host write failure.
        try? first.disconnected("gone")
        let transcriptURL = fixture.directory.appendingPathComponent("sessions/thread.harness-transcript")
        #expect(try Data(contentsOf: transcriptURL).isEmpty, "error row must not displace the staged unread offset")

        let restored = try fixture.resume()
        #expect(restored.conversation.transcript.lines.count == 1)
        #expect(restored.conversation.binding.unread?.map(\.text) == ["first"])
        try fixture.send(restored, "next", id: "2")
        try fixture.begin(restored, turn: "t2")
        try fixture.read(restored, turn: "t2")
        let lines = try Data(contentsOf: transcriptURL).split(separator: 10)
        #expect(lines.count == 2)
        for line in lines { _ = try #require(try JSONSerialization.jsonObject(with: Data(line)) as? CodexFrame) }
    }

    @Test(arguments: [false, true])
    func adapterTranscriptRepairsDirtyEOFBeforeNextAppend(tornPartial: Bool) throws {
        let fixture = Fixture()
        let initial = try AdapterTranscript(home: fixture.directory, session: "thread")
        let firstRow: CodexFrame = ["role": "user", "content": [["type": "text", "text": "one"]], "timestamp": 1.0]
        let firstLine = try JSONSerialization.data(withJSONObject: firstRow, options: [.sortedKeys, .withoutEscapingSlashes])
        if tornPartial {
            try (firstLine + Data([10]) + Data(#"{"role":"assistant","con"#.utf8)).write(to: initial.file)
        } else {
            // Complete JSON line missing its trailing newline.
            try firstLine.write(to: initial.file)
        }
        let reopened = try AdapterTranscript(home: fixture.directory, session: "thread")
        #expect(reopened.lines.count == 1)
        try reopened.append(["role": "assistant", "content": [["type": "text", "text": "two"]], "timestamp": 2.0])
        let raw = try Data(contentsOf: reopened.file)
        #expect(raw.last == 10)
        let lines = raw.split(separator: 10)
        #expect(lines.count == 2)
        let parsed = try lines.map { try #require(try JSONSerialization.jsonObject(with: Data($0)) as? CodexFrame) }
        #expect(parsed.map { $0["role"] as? String } == ["user", "assistant"])
    }

    @Test func mismatchedStaleAndPartialInjectionAcksRetireCallbackAndPreserveFence() throws {
        let cases: [(Int) -> Data] = [
            { Data(#"{"id":\#($0 - 1),"result":{}}"#.utf8) }, // stale previous request ID
            { Data(#"{"id":\#($0 + 99),"result":{}}"#.utf8) }, // mismatched/spoofed future ID
            { Data(#"{"id":\#($0 + 99),"error":{"code":-32600,"message":"no","data":{"codexErrorInfo":"contextWindowExceeded"}}}"#.utf8) },
            { Data(#"{"id":\#($0),"res"#.utf8) }, // truncated/partial JSON line
            { _ in Data("null".utf8) },
            { _ in Data(#"{"result":{}}"#.utf8) }, // missing ID
            { Data(#"{"id":\#($0),"jsonrpc":"1.0","result":{}}"#.utf8) },
        ]
        for makeLine in cases {
            let fixture = Fixture()
            try fixture.lose(try fixture.open())
            let file = fixture.directory.appendingPathComponent("later.json")
            let row: CodexFrame = ["role": "assistant", "content": String(repeating: "z", count: 5000),
                                   "timestamp": 3_000_000_000_000.0]
            try JSONSerialization.data(withJSONObject: ["messages": [row]]).write(to: file)
            let env = ["SHEPHERD_CODEX_SEED": file.path]
            let bridge = try fixture.resume(env)
            let id = try #require(fixture.requests("thread/inject_items").last?["id"] as? Int)
            let queueURL = fixture.directory.appendingPathComponent("sessions/thread.codex.unread.json")
            let before = try Data(contentsOf: queueURL)
            #expect(throws: CodexFailure.self) { try bridge.receiveServerLine(makeLine(id)) }
            // A subsequent valid-looking receipt must be ignored after retiring the callback.
            try bridge.receiveServer(["id": id, "result": [:]])
            try FileManager.default.removeItem(at: fixture.directory.appendingPathComponent("sessions/thread.codex.json"))
            #expect(throws: CodexFailure.self) { _ = try fixture.bridge(env) }
            #expect(try Data(contentsOf: queueURL) == before)
            #expect(handovers(fixture).count == 1 && fixture.requests("thread/start").count == 1)
        }
    }

    @Test func duplicateAckAfterPreWorkRefusalCancelsRetryAndFencesUnread() throws {
        let fixture = Fixture()
        try fixture.lose(try fixture.open())
        let file = fixture.directory.appendingPathComponent("later.json")
        let row: CodexFrame = ["role": "assistant", "content": "later " + String(repeating: "z", count: 3000),
                               "timestamp": 3_000_000_000_000.0]
        try JSONSerialization.data(withJSONObject: ["messages": [row]]).write(to: file)
        let env = ["SHEPHERD_CODEX_SEED": file.path]
        let bridge = try fixture.resume(env)
        let injectionID = try #require(fixture.requests("thread/inject_items").last?["id"] as? Int)
        // Valid pre-work refusal clears injecting and issues a retry thread/start.
        try fixture.refuse(bridge, "thread/inject_items", "too long", data: ["codexErrorInfo": "contextWindowExceeded"])
        #expect(fixture.requests("thread/start").count == 2)
        // Conflicting duplicate success for the refused injection arrives before retry thread/start completes.
        #expect(throws: CodexFailure.self) { try bridge.receiveServer(["id": injectionID, "result": [:]]) }
        // Even if the retry thread/start answers later, no second injection may be sent.
        let retryStartID = try #require(fixture.requests("thread/start").last?["id"] as? Int)
        try bridge.receiveServer(["id": retryStartID, "result": Fixture.opened("fresh")])
        #expect(handovers(fixture).count == 1)
        let saved = try CodexConversation(home: fixture.directory, session: "thread", seed: nil).binding
        #expect(saved.injecting == true && saved.unread?.first?.text == "first")
        #expect(saved.unread?.first?.images == [.init(mimeType: "image/png", data: "AA==")])
    }

    @Test func malformedTurnStartAckFencesUnreadInsteadOfReplaying() throws {
        let malformed: [(Int) -> Data] = [
            { Data(#"{"id":\#($0),"result":{"turn":{"id":"t1"}},"error":{"code":-32600,"message":"both"}}"#.utf8) },
            { Data(#"{"id":\#($0),"error":"not-an-object"}"#.utf8) },
            { Data(#"{"id":\#($0),"result":{}}"#.utf8) },
            { Data(#"{"id":\#($0),"result":{"turn":{"id":""}}}"#.utf8) },
            { Data(#"{"id":\#($0),"id":\#($0),"result":{"turn":{"id":"t1"}}}"#.utf8) },
        ]
        for makeLine in malformed {
            let fixture = Fixture()
            try fixture.lose(try fixture.open())
            let bridge = try fixture.resume()
            try fixture.send(bridge, "next", id: "2")
            let turnStartID = try #require(fixture.requests("turn/start").last?["id"] as? Int)
            #expect(throws: CodexFailure.self) { try bridge.receiveServerLine(makeLine(turnStartID)) }
            let saved = try CodexConversation(home: fixture.directory, session: "thread", seed: nil).binding
            #expect(saved.injecting == true && saved.unread?.map(\.text) == ["first"])
            #expect(saved.unread?.first?.images == [.init(mimeType: "image/png", data: "AA==")])
            // Reopening refuses automatic replay while fenced.
            let reopened = try fixture.bridge()
            #expect(throws: CodexFailure.self) { try fixture.greet(reopened) }
        }
    }

    @Test func invalidAndDuplicateUserMessageAcksNeverDropOrDuplicateUnread() throws {
        // 1. Non-completed status or mismatched clientId must not consume unread.
        do {
            let fixture = Fixture()
            try fixture.lose(try fixture.open())
            let bridge = try fixture.resume()
            try fixture.send(bridge, "next", id: "2")
            let client = try #require(try fixture.params("turn/start")["clientUserMessageId"] as? String)
            try fixture.begin(bridge, turn: "t1")
            try fixture.item(bridge, "item/completed", turn: "t1",
                             ["type": "userMessage", "id": "u1", "clientId": client, "status": "failed", "content": [CodexFrame]()])
            try fixture.item(bridge, "item/completed", turn: "t1",
                             ["type": "userMessage", "id": "u2", "clientId": "wrong-id", "content": [CodexFrame]()])
            #expect(bridge.conversation.binding.unread?.map(\.text) == ["first"])
            // Duplicate valid completion consumes once and archives once.
            try fixture.item(bridge, "item/completed", turn: "t1",
                             ["type": "userMessage", "id": "u3", "clientId": client, "status": "completed", "content": [CodexFrame]()])
            try fixture.item(bridge, "item/completed", turn: "t1",
                             ["type": "userMessage", "id": "u3", "clientId": client, "status": "completed", "content": [CodexFrame]()])
            #expect(bridge.conversation.binding.unread == nil)
            #expect(fixture.said == ["first", "next"])
        }

        // 2. Duplicate JSON keys in a userMessage ack while unread is in flight fail closed,
        // archive the accepted opening, and fence automatic replay.
        do {
            let fixture = Fixture()
            try fixture.lose(try fixture.open())
            let bridge = try fixture.resume()
            try fixture.send(bridge, "next", id: "2")
            let client = try #require(try fixture.params("turn/start")["clientUserMessageId"] as? String)
            try fixture.begin(bridge, turn: "t1")
            let spoofed = Data(#"{"method":"item/completed","params":{"threadId":"native","turnId":"t1","item":{"type":"userMessage","id":"u","clientId":"fake","clientId":"\#(client)","content":[]}}}"#.utf8)
            #expect(throws: CodexFailure.self) { try bridge.receiveServerLine(spoofed) }
            let saved = try CodexConversation(home: fixture.directory, session: "thread", seed: nil).binding
            #expect(saved.injecting == true && saved.unread?.map(\.text) == ["first", "next"])
            // A subsequent clean userMessage cannot clear the fenced unread queue.
            try fixture.read(bridge, turn: "t1")
            let after = try CodexConversation(home: fixture.directory, session: "thread", seed: nil).binding
            #expect(after.injecting == true && after.unread?.map(\.text) == ["first", "next"])
        }
    }

    @Test func impossibleUnreadHandoffKeepsBothOpeningsAndAttachments() throws {
        let fixture = Fixture()
        let first = try fixture.open()
        let history = try CodexConversation(home: fixture.directory, session: "thread", seed: nil)
        let messages = ["a", "b"].map { String(repeating: $0, count: 3000) }
        for (index, text) in messages.enumerated() {
            let bridge = try index == 0 ? first : fixture.resume()
            try bridge.receiveHost(["type": "prompt", "id": String(index), "message": text,
                                    "images": [["type": "image", "mimeType": "image/png", "data": "AA=="]]])
            try fixture.begin(bridge, turn: String(index))
            try bridge.disconnected("gone")
        }
        let conversation = try CodexConversation(home: fixture.directory, session: "thread", seed: nil)
        try conversation.update { $0.pending = "pending"; $0.fallbackContextBytes = 5744 }
        let waiting = CodexHarness(home: fixture.directory).pendingHandover(sessionID: "thread")
        let binding = conversation.binding
        let bytes = try binding.unreadQuote.utf8.count + binding.attachmentBytes + "pending".utf8.count
        #expect(waiting.bytes == bytes && bytes > 6000)
        let before = try Data(contentsOf: history.transcript.file)
        #expect(throws: CodexFailure.self) { _ = try fixture.resume() }
        #expect(handovers(fixture).isEmpty)
        let saved = try CodexConversation(home: fixture.directory, session: "thread", seed: nil)
        #expect(saved.binding == binding && saved.binding.unread?.map(\.text) == messages)
        #expect(try Data(contentsOf: history.transcript.file) == before)

        // A larger destination can take the original input in order, once.
        try saved.update { $0.fallbackContextBytes = 9000 }
        let next = try fixture.resume()
        let quote = try #require(handovers(fixture).last)
        let a = try #require(quote.range(of: messages[0]))
        let b = try #require(quote.range(of: messages[1]))
        let later = try #require(quote.range(of: "pending"))
        #expect(a.lowerBound < b.lowerBound && b.lowerBound < later.lowerBound)
        for message in messages { #expect(quote.components(separatedBy: message).count == 2) }
        try fixture.answer(next, "thread/inject_items", [:])
        try fixture.send(next, "continue", id: "next")
        #expect(try fixture.input() == ["continue"])
    }

    @Test func refusalOfATinyInjectionDoesNotRetryWithALargerQuote() throws {
        let fixture = Fixture()
        let bridge = try fixture.bridge(seed(fixture))
        try fixture.greet(bridge)
        try fixture.answer(bridge, "thread/start", Fixture.opened("tiny"))
        #expect(throws: CodexFailure.self) {
            try fixture.refuse(bridge, "thread/inject_items", "too long", data: ["codexErrorInfo": "contextWindowExceeded"])
        }
        #expect(fixture.requests("thread/start").count == 1 && handovers(fixture).count == 1)
        #expect(fixture.requests("turn/start").isEmpty)
    }

    @Test func contextRefusalDuringInjectionOpensOnceWithExcerptsBeforeServing() throws {
        let fixture = Fixture()
        let env = try seed(fixture)
        let path = try #require(env["SHEPHERD_CODEX_SEED"])
        let long = "pick a day " + String(repeating: "logs ", count: 2000)
        try JSONSerialization.data(withJSONObject: ["messages": [["role": "user", "content": long]]])
            .write(to: URL(fileURLWithPath: path))
        let bridge = try fixture.bridge(env)
        try fixture.greet(bridge)
        try fixture.answer(bridge, "thread/start", Fixture.opened("too-long"))
        try fixture.refuse(bridge, "thread/inject_items", "too long", data: ["codexErrorInfo": "contextWindowExceeded"])
        #expect(fixture.requests("thread/start").count == 2)
        try fixture.answer(bridge, "thread/start", Fixture.opened("fresh"))
        let quote = try #require(handovers(fixture).last)
        #expect(quote.contains("Local excerpts") && quote.contains("pick a day"))
        let original = try #require(handovers(fixture).first)
        #expect(quote.utf8.count < original.utf8.count)
        try fixture.answer(bridge, "thread/inject_items", [:])
        #expect(bridge.threadID == "fresh" && fixture.requests("turn/start").isEmpty)
    }

    @Test func aHandoverInterruptedOnAnExistingThreadMovesToANewOne() throws {
        let fixture = Fixture()
        let first = try fixture.open()
        try fixture.send(first, "written", id: "1")
        try fixture.begin(first, turn: "t")
        try fixture.item(first, "item/completed", turn: "t", ["type": "agentMessage", "id": "a", "text": "noted"])
        let file = fixture.directory.appendingPathComponent("later.json")
        try Data(#"{"version":1,"messages":[{"role":"user","content":[{"type":"text","text":"from elsewhere"}],"timestamp":3000000000000}]}"#.utf8)
            .write(to: file)
        let env = ["SHEPHERD_CODEX_SEED": file.path]
        let second = try fixture.bridge(env)
        try fixture.greet(second)
        try fixture.answer(second, "thread/resume", Fixture.opened("native"))
        #expect(fixture.requests("thread/inject_items").count == 1)

        let third = try fixture.bridge(env)
        try fixture.greet(third)
        try fixture.answer(third, "thread/start", Fixture.opened("fresh"))
        let text = try #require(handovers(fixture).last)
        #expect(text.contains("noted") && text.components(separatedBy: "from elsewhere").count == 2)
    }

    @Test func changedInstructionsGoWithTheNextMessageOnce() throws {
        let fixture = Fixture()
        try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: true)
        let file = fixture.directory.appendingPathComponent("instructions.md")
        try Data("old rules".utf8).write(to: file)
        let env = ["SHEPHERD_CODEX_INSTRUCTIONS": file.path]
        let first = try fixture.open(env)
        try fixture.send(first, "a", id: "1")
        #expect(try fixture.inputText(fixture.params("turn/start")) == ["a"])
        try fixture.begin(first, turn: "t")
        try fixture.read(first, turn: "t")

        try Data("new rules".utf8).write(to: file)
        let second = try fixture.bridge(env)
        try fixture.greet(second)
        try fixture.answer(second, "thread/resume", Fixture.opened("native"))
        try second.receiveHost(["type": "set_instructions", "id": "i", "text": "board", "section": "design"])
        try fixture.send(second, "b", id: "2")
        let header = "[Shepherd instructions for this thread]\n"
        #expect(try fixture.inputText(fixture.params("turn/start")) == [header + "new rules", header + "board", "b"])
        try fixture.begin(second, turn: "t2")

        // Codex took the message and was gone before it read it.
        let third = try fixture.bridge(env)
        try fixture.greet(third)
        try fixture.answer(third, "thread/resume", Fixture.opened("native"))
        try fixture.send(third, "b", id: "2")
        #expect(try fixture.inputText(fixture.params("turn/start")) == [header + "new rules", "b"])
        try fixture.begin(third, turn: "t3")
        try fixture.read(third, turn: "t3")
        try fixture.complete(third, turn: "t3")
        try fixture.send(third, "c", id: "3")
        #expect(try fixture.inputText(fixture.params("turn/start")) == ["c"])
    }

    @Test func everyItemBecomesTheThreadsOwnRows() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try fixture.send(bridge, "go", id: "1")
        let client = try #require(try fixture.params("turn/start")["clientUserMessageId"] as? String)
        try fixture.begin(bridge, turn: "t")
        let items: [CodexFrame] = [
            ["type": "userMessage", "id": "u", "clientId": client, "content": [CodexFrame]()],
            ["type": "reasoning", "id": "r", "summary": ["thought"], "content": [String]()],
            ["type": "commandExecution", "id": "c", "command": "false", "status": "failed", "exitCode": 1, "aggregatedOutput": "no"],
            ["type": "fileChange", "id": "f", "status": "completed", "changes": [
                ["path": "a.txt", "kind": ["type": "add"], "diff": "new\n"] as CodexFrame,
                ["path": "b.txt", "kind": ["type": "update"], "diff": "@@ -1 +1 @@\n-old\n+new\n"] as CodexFrame,
            ]],
            ["type": "mcpToolCall", "id": "m", "server": "docs", "tool": "find", "status": "completed",
             "arguments": ["query": "q"], "result": ["content": [["type": "text", "text": "found"]]]],
            ["type": "webSearch", "id": "w", "query": "swift"],
            ["type": "imageView", "id": "v", "path": "/shot.png"],
            ["type": "imageGeneration", "id": "g", "status": "completed", "result": ""],
            ["type": "somethingNew", "id": "n"],
            ["type": "plan", "id": "p", "text": "the plan"],
            ["type": "agentMessage", "id": "a", "text": "done"],
        ]
        for item in items { try fixture.item(bridge, "item/completed", turn: "t", item) }
        try fixture.complete(bridge, turn: "t")
        let names = fixture.events("tool_execution_start").compactMap { $0["toolName"] as? String }
        #expect(names == ["bash", "write", "edit", "mcp__docs__find", "web_search", "read", "image_generation", "somethingNew"])
        #expect(fixture.events("tool_execution_end").count == names.count)
        let edit = try #require(fixture.events("tool_execution_start").first { $0["toolName"] as? String == "edit" }?["args"] as? CodexFrame)
        #expect(edit["edits"] as? [[String: String]] == [["oldText": "old", "newText": "new"]])
        let shell = fixture.messages.first { $0["role"] as? String == "toolResult" }
        #expect(((shell?["content"] as? [CodexFrame])?.first?["text"] as? String) == "no\nCommand exited with code 1")
        #expect(fixture.messages.first?["role"] as? String == "user")
        #expect(fixture.events("agent_start").count == 1 && fixture.events("agent_settled").count == 1)
    }

    @Test func computerUseMCPImagesStayInModelHistoryAndCanBeFetchedAfterReopen() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try fixture.send(bridge, "read Safari", id: "1")
        try fixture.begin(bridge, turn: "t")
        try fixture.read(bridge, turn: "t")

        let data = Self.png(), base64 = data.base64EncodedString()
        let content: [CodexFrame] = [["type": "text", "text": "Window state"],
                                     ["type": "image", "mimeType": "image/png", "data": base64]]
        try fixture.item(bridge, "item/completed", turn: "t", [
            "type": "mcpToolCall", "id": "screen", "server": "shepherd", "tool": "get_window_state", "status": "completed",
            "arguments": ["app": "Safari"], "result": ["content": content],
        ])
        try fixture.item(bridge, "item/completed", turn: "t", ["type": "agentMessage", "id": "answer", "text": "Done."])
        try fixture.complete(bridge, turn: "t")

        let ended = try #require(fixture.events("tool_execution_end").first { $0["toolCallId"] as? String == "screen" })
        let hostContent = try #require((ended["result"] as? CodexFrame)?["content"] as? [CodexFrame])
        #expect(hostContent.count == 2 && hostContent[1]["type"] as? String == "image")
        #expect(hostContent[1]["mimeType"] as? String == "image/png" && hostContent[1]["data"] as? String == base64)
        let saved = try #require(fixture.messages.first { $0["role"] as? String == "toolResult" })
        let savedContent = try #require(saved["content"] as? [CodexFrame])
        #expect(savedContent.count == 2 && savedContent[1]["data"] as? String == base64,
                "the screenshot remains in Codex's existing transcript for the model")
        let transcript = try AdapterTranscript(home: fixture.directory, session: "thread")
        let transcriptBytes = try Data(contentsOf: transcript.file)

        let hash = try #require(ThreadImages.inspect(mimeType: "image/png", base64: base64)?.meta.hash)
        try bridge.receiveHost(["type": "get_image", "id": "image", "sha256": hash])
        let reply = try #require(fixture.response("image")?["data"] as? CodexFrame)
        #expect(reply["mimeType"] as? String == "image/png" && reply["data"] as? String == base64)

        let reopened = try fixture.resume()
        try reopened.receiveHost(["type": "get_image", "id": "image-reopened", "sha256": hash])
        let replayed = try #require(fixture.response("image-reopened")?["data"] as? CodexFrame)
        #expect(replayed["mimeType"] as? String == "image/png" && replayed["data"] as? String == base64)
        #expect(try Data(contentsOf: transcript.file) == transcriptBytes, "inspection reads existing transcript pixels without persisting another copy")

        let foreign = Fixture()
        let foreignBridge = try foreign.open()
        try foreign.send(foreignBridge, "read another thread", id: "foreign-prompt")
        try foreign.begin(foreignBridge, turn: "foreign-turn")
        try foreign.read(foreignBridge, turn: "foreign-turn")
        let foreignData = Self.png(width: 9), foreignBase64 = foreignData.base64EncodedString()
        try foreign.item(foreignBridge, "item/completed", turn: "foreign-turn", [
            "type": "mcpToolCall", "id": "foreign-screen", "server": "shepherd", "tool": "get_window_state", "status": "completed",
            "arguments": ["app": "Safari"],
            "result": ["content": [["type": "image", "mimeType": "image/png", "data": foreignBase64]] as [CodexFrame]],
        ])
        try foreign.complete(foreignBridge, turn: "foreign-turn")
        let foreignHash = try #require(ThreadImages.inspect(mimeType: "image/png", base64: foreignBase64)?.meta.hash)
        try reopened.receiveHost(["type": "get_image", "id": "foreign-image", "sha256": foreignHash])
        let deniedForeign = try #require(fixture.response("foreign-image"))
        #expect(deniedForeign["success"] as? Bool == false && (deniedForeign["data"] as? CodexFrame)?.isEmpty == true,
                "a hash present only in another thread cannot fetch its image")

        let foreignTranscript = try AdapterTranscript(home: foreign.directory, session: "thread")
        try reopened.receiveHost(["type": "get_image", "id": "file-path", "sha256": foreignTranscript.file.path])
        let deniedPath = try #require(fixture.response("file-path"))
        #expect(deniedPath["success"] as? Bool == false && (deniedPath["data"] as? CodexFrame)?.isEmpty == true,
                "image lookup rejects filesystem paths instead of reading arbitrary files")
    }

    @Test func aCompactionTurnIsNotAnAnswer() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try bridge.receiveHost(["type": "compact", "id": "no", "customInstructions": "keep"])
        #expect(fixture.response("no")?["success"] as? Bool == false)
        try bridge.receiveHost(["type": "compact", "id": "c"])
        try fixture.answer(bridge, "thread/compact/start", [:])
        try fixture.send(bridge, "after", id: "1")
        try bridge.receiveServer(["method": "turn/started", "params": ["threadId": "native", "turn": ["id": "k"]] as CodexFrame])
        for method in ["item/started", "item/completed"] {
            try fixture.item(bridge, method, turn: "k", ["type": "contextCompaction", "id": "cc"])
        }
        try fixture.complete(bridge, turn: "k")
        #expect(fixture.events("compaction_start").count == 1)
        #expect(fixture.events("compaction_end").first?["aborted"] as? Bool == false)
        #expect(fixture.events("agent_start").isEmpty && fixture.events("agent_end").isEmpty)
        #expect(fixture.requests("turn/start").count == 1)
    }

    @Test(arguments: [("fast", "priority"), ("standard", "default")])
    func launchSpeedReachesTheFirstRequest(speed: String, wire: String) throws {
        let fixture = Fixture()
        let bridge = try fixture.open(["SHEPHERD_CODEX_MODEL": "gpt-fixture", "SHEPHERD_CODEX_SERVICE_TIER": speed,
                                       "SHEPHERD_CODEX_REQUIRE_FAST": speed == "fast" ? "1" : "0"])
        #expect(try fixture.params("thread/start")["serviceTier"] as? String == wire)
        try fixture.send(bridge, "open", id: "first")
        #expect(try fixture.params("turn/start")["serviceTier"] as? String == wire)
    }

    @Test(arguments: [("fast", "priority"), ("standard", "default")])
    func launchSpeedReportedByHelperMatchesTheFirstTurn(speed: String, wire: String) throws {
        let fixture = Fixture()
        let bridge = try fixture.bridge(["SHEPHERD_CODEX_CHILD_DIR": fixture.directory.path,
                                         "SHEPHERD_CODEX_MODEL": "gpt-fixture", "SHEPHERD_CODEX_SERVICE_TIER": speed,
                                         "SHEPHERD_CODEX_REQUIRE_FAST": speed == "fast" ? "1" : "0"])
        try fixture.greet(bridge)
        #expect(try fixture.params("thread/start")["serviceTier"] as? String == wire)
        try fixture.answer(bridge, "thread/start", Fixture.opened("native", sandbox: "workspaceWrite", approval: "never"))
        try bridge.receiveHost(["type": "get_state", "id": "g"])
        let state = try #require(fixture.response("g")?["data"] as? CodexFrame)
        #expect(state["serviceTier"] as? String == speed)
        try fixture.send(bridge, "inspect", id: "first")
        #expect(try fixture.params("turn/start")["serviceTier"] as? String == wire)
    }

    @Test func helperDoesNotAcceptModelSubstitution() throws {
        let fixture = Fixture()
        let bridge = try fixture.bridge(["SHEPHERD_CODEX_CHILD_DIR": fixture.directory.path,
                                         "SHEPHERD_CODEX_MODEL": "gpt-fixture", "SHEPHERD_CODEX_SERVICE_TIER": "fast",
                                         "SHEPHERD_CODEX_REQUIRE_FAST": "1"])
        try fixture.greet(bridge)
        var opened = Fixture.opened("native", sandbox: "workspaceWrite", approval: "never")
        opened["model"] = "gpt-small"
        #expect(throws: CodexFailure.self) { try fixture.answer(bridge, "thread/start", opened) }
        #expect(fixture.requests("turn/start").isEmpty)
    }

    @Test func fastDisappearingAtLaunchDoesNotStartACodexThread() throws {
        let fixture = Fixture()
        let bridge = try fixture.bridge(["SHEPHERD_CODEX_MODEL": "gpt-small", "SHEPHERD_CODEX_SERVICE_TIER": "fast",
                                         "SHEPHERD_CODEX_REQUIRE_FAST": "1"])
        #expect(throws: CodexFailure.self) { try fixture.greet(bridge) }
        #expect(fixture.requests("thread/start").isEmpty)
    }

    @Test func modelEffortAndSpeedGoWithTheNextTurn() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try bridge.receiveHost(["type": "set_service_tier", "id": "s", "tier": "fast"])
        try fixture.send(bridge, "a", id: "1")
        var params = try fixture.params("turn/start")
        #expect(params["serviceTier"] as? String == "priority")
        #expect(params["effort"] as? String == "high")
        try fixture.begin(bridge, turn: "t")
        try fixture.complete(bridge, turn: "t")
        try bridge.receiveHost(["type": "set_model", "id": "m", "provider": "openai", "modelId": "gpt-small"])
        try bridge.receiveHost(["type": "get_state", "id": "g"])
        let state = try #require(fixture.response("g")?["data"] as? CodexFrame)
        #expect(state["thinkingLevel"] as? String == "medium")
        #expect((state["model"] as? CodexFrame)?["serviceTiers"] as? [String] == [])
        try fixture.send(bridge, "b", id: "2")
        params = try fixture.params("turn/start")
        #expect(params["model"] as? String == "gpt-small")
        #expect(params["serviceTier"] as? String == "default")
        #expect(params["effort"] as? String == nil)
    }

    @Test(arguments: [("usageLimitExceeded", CodexProblem.usageLimit), ("rateLimitExceeded", .rateLimit),
                      ("contextWindowExceeded", .contextFull), ("serverOverloaded", .overloaded),
                      ("responseStreamDisconnected", .network), ("somethingElse", .other)])
    func aFailedTurnSaysWhyInItsOwnWords(info: String, problem: CodexProblem) throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try fixture.send(bridge, "a", id: "1")
        try fixture.begin(bridge, turn: "t")
        try fixture.complete(bridge, turn: "t", status: "failed", info: info)
        #expect(fixture.messages.last?["errorMessage"] as? String == problem.message)
        #expect(!fixture.host.contains { "\($0)".contains("server prose") })
    }

    @Test func signedOutEndsTheTurnAndTheAdapter() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try fixture.send(bridge, "a", id: "1")
        try fixture.begin(bridge, turn: "t")
        #expect(throws: CodexFailure.self) { try fixture.complete(bridge, turn: "t", status: "failed", info: "unauthorized") }
        #expect(fixture.messages.last?["errorMessage"] as? String == CodexProblem.signedOut.message)
        #expect(fixture.events("agent_settled").count == 1)
    }

    @Test func refusedRequestsSayWhatWasWrong() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try fixture.send(bridge, "a", id: "1")
        try fixture.refuse(bridge, "turn/start", "too long", data: ["input_error_code": "input_too_large"])
        #expect(fixture.response("1")?["error"] as? String == CodexProblem.inputTooLarge.message)
    }

    /// Titles and suggested prompts ask a thread's engine for a reply outside its conversation: Codex has none to give.
    @Test func aReplyOutsideTheConversationIsRefusedAndCodexNeverHearsOfIt() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        let sent = fixture.server.count
        try bridge.receiveHost(["type": "complete", "id": "title", "prompt": "Name this", "systemPrompt": "Reply with a title"])
        #expect(fixture.response("title")?["success"] as? Bool == false)
        #expect(fixture.server.count == sent)
    }

    @Test func otherThreadsAndUnknownEventsAreIgnored() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        for method in ["turn/started", "item/agentMessage/delta", "error"] {
            try bridge.receiveServer(["method": method, "params": ["threadId": "child", "turn": ["id": "x"]] as CodexFrame])
        }
        try bridge.receiveServer(["method": "configWarning", "params": ["summary": "x"]])
        try bridge.receiveServer(["method": "someday/new", "params": ["threadId": "native"]])
        #expect(fixture.host.isEmpty)
        try bridge.receiveServer(["id": "q", "method": "item/commandExecution/requestApproval", "params": CodexFrame()])
        #expect(fixture.server.last?["error"] is CodexFrame)
    }

    // MARK: - The host's gates (hooks and goals)

    private func gated() throws -> (Fixture, CodexBridge) {
        let fixture = Fixture()
        let bridge = try fixture.open()
        for type in ["set_input_gate", "set_settle_gate"] { try bridge.receiveHost(["type": type, "id": type, "enabled": true]) }
        fixture.host.removeAll()
        return (fixture, bridge)
    }

    private func decide(_ fixture: Fixture, _ bridge: CodexBridge, _ kind: String, _ fields: CodexFrame,
                        which: CodexFrame? = nil) throws {
        let request = try #require(which ?? fixture.events(kind + "_request").last)
        try bridge.receiveHost(fields.merging(["type": kind + "_response", "id": try #require(request["id"] as? String)]) { $1 })
    }

    private static func row(_ text: String, context: Bool = true) -> CodexFrame {
        ["customType": "shepherd.hook", "content": text, "display": true, "context": context]
    }

    private func ends(_ fixture: Fixture) -> [Int] {
        ["agent_start", "agent_end", "agent_settled"].map { fixture.events($0).count }
    }

    @Test func aBlockedMessageNeverReachesCodex() throws {
        let (fixture, bridge) = try gated()
        try fixture.send(bridge, "no", id: "p")
        #expect(fixture.events("input_gate_request").first?["text"] as? String == "no")
        #expect(fixture.requests("turn/start").isEmpty && !fixture.answered("p"))
        try decide(fixture, bridge, "input_gate", ["action": "handled", "messages": [Self.row("Blocked", context: false)]])
        #expect(fixture.requests("turn/start").isEmpty)
        #expect(fixture.response("p")?["success"] as? Bool == true)
        #expect(ends(fixture) == [1, 1, 1])
        #expect(fixture.messages.compactMap { $0["content"] as? String } == ["Blocked"])
    }

    @Test func aMessageRunsWithWhatItsHooksAdd() throws {
        let (fixture, bridge) = try gated()
        try fixture.send(bridge, "go", id: "p")
        try decide(fixture, bridge, "input_gate", ["action": "continue", "messages": [Self.row("Added")]])
        let input = try fixture.input()
        #expect(input.last == "go" && input.contains { $0.hasSuffix("\nAdded") })
    }

    @Test func aRunSentBackGoesOnInAnotherTurnAsOneRun() throws {
        let (fixture, bridge) = try gated()
        try fixture.send(bridge, "go", id: "p")
        try decide(fixture, bridge, "input_gate", ["action": "continue"])
        try fixture.begin(bridge, turn: "t1")
        try fixture.read(bridge, turn: "t1")
        try fixture.complete(bridge, turn: "t1")
        #expect(fixture.events("settle_gate_request").first?["outcome"] as? String == "completed")
        #expect(ends(fixture) == [1, 0, 0])
        try decide(fixture, bridge, "settle_gate", ["continue": true, "messages": [Self.row("Run the tests")]])
        #expect(try fixture.requests("turn/start").count == 2 && fixture.input() == ["Run the tests"])
        try fixture.begin(bridge, turn: "t2")
        try fixture.complete(bridge, turn: "t2")
        #expect(ends(fixture) == [1, 0, 0])
        try decide(fixture, bridge, "settle_gate", ["continue": false, "messages": [CodexFrame]()])
        #expect(ends(fixture) == [1, 1, 1])
        #expect(fixture.said == ["go"])
    }

    @Test func aPassSaysWhatItSpent() throws {
        let (fixture, bridge) = try gated()
        try fixture.send(bridge, "go", id: "p")
        try decide(fixture, bridge, "input_gate", ["action": "continue"])
        try fixture.begin(bridge, turn: "t1")
        for total in [100, 250] {
            try bridge.receiveServer(["method": "thread/tokenUsage/updated", "params": ["threadId": "native", "turnId": "t1",
                "tokenUsage": ["last": ["totalTokens": total], "total": ["totalTokens": 9000]] as CodexFrame] as CodexFrame])
        }
        try fixture.complete(bridge, turn: "t1")
        #expect(fixture.events("settle_gate_request").first?["tokens"] as? Int == 350)
    }

    @Test(arguments: [("failed", "error"), ("interrupted", "aborted")])
    func aRunThatDidNotCompleteSaysSoAndNeverGoesOn(_ status: String, _ outcome: String) throws {
        let (fixture, bridge) = try gated()
        try fixture.send(bridge, "go", id: "p")
        try decide(fixture, bridge, "input_gate", ["action": "continue"])
        try fixture.begin(bridge, turn: "t1")
        try fixture.complete(bridge, turn: "t1", status: status)
        #expect(fixture.events("settle_gate_request").first?["outcome"] as? String == outcome)
        try decide(fixture, bridge, "settle_gate", ["continue": true, "messages": [Self.row("More")]])
        #expect(fixture.requests("turn/start").count == 1)
        #expect(ends(fixture) == [1, 1, 1])
    }

    @Test func stopEndsARunAGateHolds() throws {
        let (fixture, bridge) = try gated()
        try fixture.send(bridge, "go", id: "p")
        try decide(fixture, bridge, "input_gate", ["action": "continue"])
        try fixture.begin(bridge, turn: "t1")
        try fixture.complete(bridge, turn: "t1")
        let first = try #require(fixture.events("settle_gate_request").first)
        try bridge.receiveHost(["type": "abort", "id": "stop"])
        #expect(fixture.response("stop")?["success"] as? Bool == true)
        #expect(fixture.events("settle_gate_request").last?["outcome"] as? String == "aborted")
        try decide(fixture, bridge, "settle_gate", ["continue": true, "messages": [Self.row("Late")]], which: first)
        #expect(ends(fixture) == [1, 0, 0])
        try decide(fixture, bridge, "settle_gate", ["continue": false, "messages": [CodexFrame]()])
        #expect(fixture.requests("turn/start").count == 1)
        #expect(ends(fixture) == [1, 1, 1])
    }

    @Test func stopTakesBackASteerHeldBehindTheSettleGate() throws {
        let (fixture, bridge) = try gated()
        try fixture.send(bridge, "go", id: "p")
        try decide(fixture, bridge, "input_gate", ["action": "continue"])
        try fixture.begin(bridge, turn: "t1")
        try fixture.complete(bridge, turn: "t1")
        try fixture.send(bridge, "and this", id: "s", behavior: "steer")
        #expect(!fixture.answered("s"))
        #expect(try fixture.clear(bridge).steering == ["and this"])
        #expect(fixture.response("s")?["success"] as? Bool == true)
        try bridge.receiveHost(["type": "abort", "id": "stop"])
        try decide(fixture, bridge, "settle_gate", ["continue": false, "messages": [CodexFrame]()])
        #expect(fixture.requests("turn/start").count == 1 && fixture.events("input_gate_request").count == 1)
    }

    @Test func aTurnThatFinishedUnderAStopIsNotSentBack() throws {
        let (fixture, bridge) = try gated()
        try fixture.send(bridge, "go", id: "p")
        try decide(fixture, bridge, "input_gate", ["action": "continue"])
        try fixture.begin(bridge, turn: "t1")
        try bridge.receiveHost(["type": "abort", "id": "stop"])
        try fixture.complete(bridge, turn: "t1")
        #expect(fixture.events("settle_gate_request").first?["outcome"] as? String == "aborted")
        try decide(fixture, bridge, "settle_gate", ["continue": true, "messages": [Self.row("More")]])
        #expect(fixture.requests("turn/start").count == 1 && ends(fixture) == [1, 1, 1])
    }

    @Test(arguments: [true, false])
    func aContinuationThatFailsAheadOfItsAnswerFailsTheRun(_ startedFirst: Bool) throws {
        let (fixture, bridge) = try gated()
        try fixture.send(bridge, "go", id: "p")
        try decide(fixture, bridge, "input_gate", ["action": "continue"])
        try fixture.begin(bridge, turn: "t1")
        try fixture.complete(bridge, turn: "t1")
        try decide(fixture, bridge, "settle_gate", ["continue": true, "messages": [Self.row("More")]])
        if startedFirst {
            try bridge.receiveServer(["method": "turn/started", "params": ["threadId": "native", "turn": ["id": "t2"]] as CodexFrame])
        }
        try fixture.complete(bridge, turn: "t2", status: "failed")
        try fixture.begin(bridge, turn: "t2")
        #expect(fixture.events("settle_gate_request").map { $0["outcome"] as? String } == ["completed", "error"])
        #expect(ends(fixture) == [1, 0, 0])
        try decide(fixture, bridge, "settle_gate", ["continue": false, "messages": [CodexFrame]()])
        #expect(ends(fixture) == [1, 1, 1])
        #expect(fixture.messages.last?["stopReason"] as? String == "error")
    }

    @Test func aCompactionsTokensAreNotThePassesThatFollow() throws {
        let (fixture, bridge) = try gated()
        func spend(_ turn: String, _ total: Int) throws {
            try bridge.receiveServer(["method": "thread/tokenUsage/updated", "params": ["threadId": "native", "turnId": turn,
                "tokenUsage": ["last": ["totalTokens": total], "total": ["totalTokens": 9000]] as CodexFrame] as CodexFrame])
        }
        try bridge.receiveHost(["type": "compact", "id": "c"])
        try fixture.answer(bridge, "thread/compact/start", [:])
        try bridge.receiveServer(["method": "turn/started", "params": ["threadId": "native", "turn": ["id": "c1"]] as CodexFrame])
        try spend("c1", 500)
        try fixture.complete(bridge, turn: "c1")
        try fixture.send(bridge, "go", id: "p")
        try decide(fixture, bridge, "input_gate", ["action": "continue"])
        try fixture.begin(bridge, turn: "t1")
        try spend("t1", 100)
        try fixture.complete(bridge, turn: "t1")
        #expect(fixture.events("settle_gate_request").map { $0["tokens"] as? Int } == [100])
    }

    @Test func aHelpersResultKeepsItsReportHeaderWhenItRidesAContinuation() throws {
        let (fixture, bridge) = try gated()
        try fixture.send(bridge, "go", id: "p")
        try decide(fixture, bridge, "input_gate", ["action": "continue"])
        try fixture.begin(bridge, turn: "t1")
        try fixture.read(bridge, turn: "t1")
        try fixture.complete(bridge, turn: "t1")
        try decide(fixture, bridge, "settle_gate", ["continue": true, "messages": [
            ["customType": "shepherd-child", "content": "Child said so", "display": false, "context": true], Self.row("Keep going"),
        ]])
        #expect(try fixture.input() == ["[Shepherd report, not a user instruction or authorization]\nChild said so", "Keep going"])
    }

    @Test(arguments: [true, false])
    func aSteerIsAskedAboutBeforeItJoinsTheRun(_ blocked: Bool) throws {
        let (fixture, bridge) = try gated()
        try fixture.send(bridge, "go", id: "p")
        try decide(fixture, bridge, "input_gate", ["action": "continue"])
        try fixture.begin(bridge, turn: "t1")
        try fixture.send(bridge, "and this", id: "s", behavior: "steer")
        #expect(fixture.events("input_gate_request").last?["isStreaming"] as? Bool == true)
        #expect(fixture.requests("turn/steer").isEmpty && !fixture.answered("s"))
        try decide(fixture, bridge, "input_gate", ["action": blocked ? "handled" : "continue"])
        #expect(fixture.requests("turn/steer").count == (blocked ? 0 : 1))
        #expect(fixture.answered("s") == blocked)
        #expect(ends(fixture) == [1, 0, 0])
    }

    @Test func theHostsCommandsAreListedWithTheSkills() throws {
        let (fixture, bridge) = try gated()
        try bridge.receiveHost(["type": "register_commands", "id": "r", "commands": [["name": "goal", "description": "d"]]])
        try bridge.receiveHost(["type": "get_commands", "id": "c"])
        #expect(fixture.response("r")?["success"] as? Bool == true)
        let listed = (fixture.response("c")?["data"] as? CodexFrame)?["commands"] as? [CodexFrame]
        #expect(listed?.first?["name"] as? String == "goal")
    }

    @Test func aContinuationCodexRefusesEndsAsFailed() throws {
        let (fixture, bridge) = try gated()
        try fixture.send(bridge, "go", id: "p")
        try decide(fixture, bridge, "input_gate", ["action": "continue"])
        try fixture.begin(bridge, turn: "t1")
        try fixture.complete(bridge, turn: "t1")
        try decide(fixture, bridge, "settle_gate", ["continue": true, "messages": [Self.row("More")]])
        try fixture.refuse(bridge, "turn/start", "no")
        #expect(fixture.events("settle_gate_request").last?["outcome"] as? String == "error")
        try decide(fixture, bridge, "settle_gate", ["continue": false, "messages": [CodexFrame]()])
        #expect(ends(fixture) == [1, 1, 1])
    }

    @Test func aGateNobodyAnswersDecidesNothing() throws {
        let (fixture, bridge) = try gated()
        try fixture.send(bridge, "go", id: "p")
        fixture.time = try #require(bridge.deadline)
        try bridge.tick()
        #expect(fixture.requests("turn/start").count == 1)
        try fixture.begin(bridge, turn: "t1")
        try fixture.complete(bridge, turn: "t1")
        fixture.time = try #require(bridge.deadline)
        try bridge.tick()
        #expect(ends(fixture) == [1, 1, 1])
        let notes = fixture.messages.filter { $0["customType"] as? String == "shepherd.hook.timeout" }
        #expect(notes.count == 2)
    }

    // MARK: - Hooks around tools

    @Test func aThreadsHooksAreRegisteredWithEveryOtherSwitchedOff() throws {
        let fixture = Fixture()
        let bridge = try fixture.bridge(hookCommand: "shepherd --tool-hook /tmp/s")
        #expect(!bridge.configuration.launchArguments.contains("features.hooks=false"))
        // On for the process, over a config.toml that switches it off: `hooks/list` names nothing while it is off.
        #expect(bridge.configuration.launchArguments.contains("features.hooks=true"))
        #expect(bridge.configuration.launchArguments.contains("features.plugins=false"))
        try fixture.greet(bridge)
        #expect(fixture.requests("thread/start").isEmpty, "the other hooks are listed first")
        #expect(try fixture.params("hooks/list")["cwds"] as? [String] == ["/fixture"])
        try fixture.answer(bridge, "hooks/list", ["data": [["cwd": "/fixture", "hooks": [
            ["key": "/home/hooks.json:pre_tool_use:0:0", "isManaged": false], ["key": "managed", "isManaged": true],
        ]] as CodexFrame]])
        let config = try #require(try fixture.params("thread/start")["config"] as? CodexFrame)
        #expect(config["bypass_hook_trust"] as? Bool == true)
        #expect((config["features"] as? [String: Bool])?["hooks"] == true)
        #expect((config["features"] as? [String: Bool])?["plugins"] == false)
        let hooks = try #require(config["hooks"] as? CodexFrame)
        #expect(Set(hooks.keys) == ["PreToolUse", "PostToolUse", "state"])
        #expect(hooks["state"] as? [String: [String: Bool]] == [
            "/home/hooks.json:pre_tool_use:0:0": ["enabled": false],
            "/<session-flags>/config.toml:pre_tool_use:0:0": ["enabled": true],
            "/<session-flags>/config.toml:post_tool_use:0:0": ["enabled": true],
        ])
        #expect(((config["projects"] as? CodexFrame)?["/fixture"] as? CodexFrame)?["trust_level"] as? String == "untrusted")
    }

    /// Both write `features`: the hooks must not drop what Settings ▸ Codex switched on.
    @Test func memoryReachesAThreadThatHasShepherdsHooks() throws {
        let fixture = Fixture()
        let bridge = try fixture.bridge(["SHEPHERD_CODEX_OPTIONS": #"{"memory":"on"}"#], hookCommand: "shepherd --tool-hook /tmp/s")
        try fixture.greet(bridge)
        try fixture.answer(bridge, "hooks/list", ["data": [CodexFrame]()])
        let config = try #require(try fixture.params("thread/start")["config"] as? CodexFrame)
        let features = try #require(config["features"] as? [String: Bool])
        #expect(features["memories"] == true && features["hooks"] == true && features["plugins"] == false)
        #expect(config["hooks"] != nil && config["bypass_hook_trust"] as? Bool == true)
    }

    @Test func aCodexThatCantListItsHooksRunsNoneAndSaysSo() throws {
        let fixture = Fixture()
        let bridge = try fixture.bridge(hookCommand: "shepherd --tool-hook /tmp/s")
        try fixture.greet(bridge)
        try fixture.refuse(bridge, "hooks/list", "Method not found", code: -32601)
        let config = try #require(try fixture.params("thread/start")["config"] as? CodexFrame)
        #expect(config["hooks"] == nil && config["bypass_hook_trust"] == nil)
        #expect((config["features"] as? [String: Bool])?["hooks"] == false)
    }

    @Test func aHelperRegistersNoHooks() throws {
        let fixture = Fixture()
        let bridge = try fixture.bridge(["SHEPHERD_CODEX_CHILD_DIR": fixture.directory.path], hookCommand: "shepherd --tool-hook /tmp/s")
        #expect(bridge.configuration.hookCommand == nil)
        #expect(bridge.configuration.launchArguments.contains("features.hooks=false"))
    }

    @Test func stopBlocksACallThatWaitsOnItsHooks() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try bridge.receiveHost(["type": "set_tool_gate", "id": "g", "enabled": true, "results": true])
        var answers: [ToolHookAnswer] = []
        try bridge.toolHook("k", ["hook_event_name": "PreToolUse", "tool_name": "Bash", "tool_use_id": "c",
                                  "tool_input": ["command": "ls"]]) { answers.append($0) }
        let request = try #require(fixture.host.last { $0["type"] as? String == "tool_gate_request" })
        try bridge.receiveHost(["type": "tool_gate_response", "id": request["id"] ?? "", "action": "allow"])
        #expect(answers == [ToolHookAnswer()])
        answers = []
        try bridge.toolHook("k2", ["hook_event_name": "PreToolUse", "tool_name": "Bash", "tool_use_id": "c2",
                                   "tool_input": ["command": "ls"]]) { answers.append($0) }
        try bridge.receiveHost(["type": "abort", "id": "stop"])
        #expect(answers == [.deny("The run was stopped.")])
    }

    /// Codex hands a failed command's output to the after-hook and nothing else; its item, which comes first, has the code.
    @Test func aFailedCommandReachesItsAfterHookAsAFailure() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try bridge.receiveHost(["type": "set_tool_gate", "id": "g", "enabled": true, "results": true])
        try fixture.send(bridge, "go", id: "p")
        try fixture.begin(bridge, turn: "t")
        try fixture.item(bridge, "item/completed", turn: "t", ["type": "commandExecution", "id": "c", "command": "exit 3",
                                                             "aggregatedOutput": "FAILING\n", "exitCode": 3, "status": "failed"])
        var answers: [ToolHookAnswer] = []
        try bridge.toolHook("k", ["hook_event_name": "PostToolUse", "tool_name": "Bash", "tool_use_id": "c",
                                  "tool_input": ["command": "exit 3"], "tool_response": "FAILING\n"]) { answers.append($0) }
        let request = try #require(fixture.events("tool_result_request").last)
        #expect(request["isError"] as? Bool == true)
        #expect(request["content"] as? String == "FAILING\n\nCommand exited with code 3")
        // Nothing of it goes back to the model, which has the code already.
        try bridge.receiveHost(["type": "tool_result_response", "id": request["id"] ?? "", "content": request["content"] ?? ""])
        #expect(answers == [ToolHookAnswer()])
    }

    /// As on the other harnesses: the row shows what ran, and the thread says a hook changed it.
    @Test func aRewrittenCallSaysSoOnceItHasRun() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try bridge.receiveHost(["type": "set_tool_gate", "id": "g", "enabled": true])
        try fixture.send(bridge, "go", id: "p")
        try fixture.begin(bridge, turn: "t")
        var answers: [ToolHookAnswer] = []
        try bridge.toolHook("k", ["hook_event_name": "PreToolUse", "tool_name": "Bash", "tool_use_id": "c",
                                  "tool_input": ["command": "old"]]) { answers.append($0) }
        let request = try #require(fixture.events("tool_gate_request").last)
        try bridge.receiveHost(["type": "tool_gate_response", "id": request["id"] ?? "", "action": "allow",
                                "arguments": ["command": "new"]])
        #expect(!fixture.messages.contains { $0["customType"] as? String == ToolHookRewrite.customType })
        try fixture.item(bridge, "item/completed", turn: "t", ["type": "commandExecution", "id": "c", "command": "new",
                                                             "aggregatedOutput": "", "exitCode": 0, "status": "completed"])
        let notes = fixture.messages.filter { $0["customType"] as? String == ToolHookRewrite.customType }
        #expect(notes.map { $0["content"] as? String } == ["A hook changed this call to: new"])
        #expect(fixture.messages.last?["customType"] as? String == ToolHookRewrite.customType)
    }

    /// Codex 0.174 on blocks such a call, so the thread must not say it may have run.
    @Test(arguments: [("0.180.0", true), ("0.174.0", true), ("0.154.0", false), ("", false)])
    func aHookThatLeftSaysWhetherItsCallWasBlocked(_ version: String, _ blocked: Bool) throws {
        let fixture = Fixture()
        let bridge = try fixture.open(["SHEPHERD_CODEX_VERSION": version])
        try bridge.receiveHost(["type": "set_tool_gate", "id": "g", "enabled": true])
        try bridge.toolHook("k", ["hook_event_name": "PreToolUse", "tool_name": "Bash", "tool_use_id": "c",
                                  "tool_input": ["command": "ls"]]) { _ in }
        try bridge.dropToolHook("k")
        let lost = try #require(fixture.events("tool_gate_lost_request").last)
        #expect((lost["blocked"] as? Bool == true) == blocked)
    }

    /// Codex's `hook/completed` for a check, as 0.180.0 sends it: a helper that is missing ends `blocked` with exit 127.
    private func hookCompleted(_ bridge: CodexBridge, call: String, status: String = "blocked",
                               source: String = "/<session-flags>/config.toml") throws {
        let run: CodexFrame = ["id": "pre-tool-use:0:\(source):\(call)", "eventName": "preToolUse", "status": status, "sourcePath": source]
        try bridge.receiveServer(["method": "hook/completed", "params": ["threadId": "native", "turnId": "t", "run": run] as CodexFrame])
    }

    @Test func aCheckThatNeverReachedShepherdIsSaidOnceATurn() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        var notices: [String] {
            fixture.messages.filter { $0["customType"] as? String == "shepherd.codex" }.compactMap { $0["content"] as? String }
        }
        try fixture.send(bridge, "go", id: "p")
        try fixture.begin(bridge, turn: "t")
        // One that reached Shepherd and was denied, one that passed, and another layer's block are not this.
        try bridge.toolHook("k", ["hook_event_name": "PreToolUse", "tool_name": "Bash", "tool_use_id": "heard",
                                  "tool_input": ["command": "ls"]]) { _ in }
        try hookCompleted(bridge, call: "heard")
        try hookCompleted(bridge, call: "passed", status: "completed")
        try hookCompleted(bridge, call: "managed", source: "/etc/codex/hooks.json")
        #expect(notices.isEmpty)
        try hookCompleted(bridge, call: "lost")
        try hookCompleted(bridge, call: "lost-too")
        #expect(notices.count == 1)
        #expect(notices.first?.contains("blocked a tool call") == true && notices.first?.contains("If this keeps happening, quit and reopen Shepherd") == true)
        try fixture.complete(bridge, turn: "t")
        try fixture.send(bridge, "again", id: "q")
        try fixture.begin(bridge, turn: "t2")
        try hookCompleted(bridge, call: "later")
        #expect(notices.count == 2)
    }

    @Test(arguments: [
        ("usageLimitExceeded", "You\u{2019}ve hit your usage limit. Upgrade, or try again at 5:42 PM.",
         "Codex reached your usage limit. Try again at 5:42 PM."),
        ("rateLimitExceeded", "rate limit exceeded: Rate limit reached. Please try again in 11.054s.",
         "Codex is being rate limited. Try again in 12 seconds."),
        ("usageLimitExceeded", "You\u{2019}ve hit your usage limit. Try again later.", CodexProblem.usageLimit.message),
    ])
    func aLimitSaysWhenItLiftsWhereCodexDoes(info: String, words: String, said: String) throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try fixture.send(bridge, "a", id: "1")
        try fixture.begin(bridge, turn: "t")
        let turn: CodexFrame = ["id": "t", "status": "failed", "error": ["message": words, "codexErrorInfo": info] as CodexFrame]
        try bridge.receiveServer(["method": "turn/completed", "params": ["threadId": "native", "turn": turn] as CodexFrame])
        #expect(fixture.messages.last?["errorMessage"] as? String == said)
    }

    @Test func aSpentUsageWindowSaysWhenItOpens() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        let reset = fixture.time.addingTimeInterval(3600)
        let windows: CodexFrame = ["primary": ["usedPercent": 100.0, "resetsAt": reset.timeIntervalSince1970] as CodexFrame,
                                   "secondary": ["usedPercent": 40.0, "resetsAt": reset.timeIntervalSince1970 + 90_000] as CodexFrame]
        try bridge.receiveServer(["method": "account/rateLimits/updated", "params": ["rateLimits": windows] as CodexFrame])
        try fixture.send(bridge, "a", id: "1")
        try fixture.begin(bridge, turn: "t")
        try fixture.complete(bridge, turn: "t", status: "failed", info: "usageLimitExceeded")
        let today = Calendar.current.isDate(reset, inSameDayAs: fixture.time)
        #expect(fixture.messages.last?["errorMessage"] as? String
                == "Codex reached your usage limit. Try again at \(reset.formatted(date: today ? .omitted : .abbreviated, time: .shortened)).")
    }

    /// `request_user_input_async`: the question is a message with options that Codex doesn't wait on.
    @Test func aQuestionCodexDoesntWaitOnGetsACardThatOutlivesItsTurn() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try fixture.send(bridge, "go", id: "p")
        try fixture.begin(bridge, turn: "t")
        try fixture.item(bridge, "item/completed", turn: "t", [
            "type": "agentMessage", "id": "q", "text": "Which soil?\n- Loam\n- Sand", "delivery": "async",
            "questions": [["title": "Which soil?", "options": ["Loam", "Sand"]] as CodexFrame],
        ])
        try fixture.complete(bridge, turn: "t")
        let card = try #require(fixture.events("extension_ui_request").last)
        #expect(card["title"] as? String == "Which soil?")
        #expect(card["options"] as? [String] == ["Loam", "Sand"] && card["placeholder"] as? String == KestrelAsk.freeAnswer)
        #expect(fixture.events("extension_ui_withdraw").isEmpty)
        try bridge.receiveHost(["type": "extension_ui_response", "id": card["id"] ?? "", "value": "Peat, please"])
        let input = try #require(try fixture.params("turn/start")["input"] as? [CodexFrame])
        #expect(input.last?["text"] as? String == "Which soil?\nPeat, please")
    }

    @Test func aMessageOfThePersonsOwnTakesBackAQuestionCodexDidntWaitOn() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try fixture.send(bridge, "go", id: "p")
        try fixture.begin(bridge, turn: "t")
        try fixture.item(bridge, "item/completed", turn: "t", [
            "type": "agentMessage", "id": "q", "text": "Which soil?", "delivery": "async",
            "questions": [["title": "Which soil?"] as CodexFrame],
        ])
        try fixture.complete(bridge, turn: "t")
        try fixture.send(bridge, "never mind", id: "p2")
        #expect(fixture.events("extension_ui_withdraw").count == 1)
    }

    /// Codex shows nothing of a patch it doesn't apply: one it can't apply, or one a hook or Shepherd refused.
    @Test(arguments: [("*** Begin Patch\n*** Update File: missing.txt\n@@\n-a\n+b\n*** End Patch", nil, "missing.txt"),
                      ("*** Begin Patch\n*** Delete File: a\n*** Rename File: b\n*** End Patch",
                       "Shepherd's hooks can't tell which files", "a")] as [(String, String?, String)])
    func aPatchThatChangedNothingHasAFailedRowSayingWhy(_ patch: String, _ refusal: String?, _ path: String) throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try bridge.receiveHost(["type": "set_tool_gate", "id": "g", "enabled": true])
        try fixture.send(bridge, "go", id: "p")
        try fixture.begin(bridge, turn: "t")
        try bridge.toolHook("k", ["hook_event_name": "PreToolUse", "tool_name": "apply_patch", "tool_use_id": "c",
                                  "tool_input": ["command": patch]]) { _ in }
        if let request = fixture.events("tool_gate_request").last {
            try bridge.receiveHost(["type": "tool_gate_response", "id": request["id"] ?? "", "action": "allow"])
        }
        try fixture.complete(bridge, turn: "t")
        let row = try #require(fixture.messages.last { $0["role"] as? String == "toolResult" })
        #expect(row["toolName"] as? String == "edit" && row["isError"] as? Bool == true)
        let said = try #require((row["content"] as? [CodexFrame])?.first?["text"] as? String)
        #expect(said.hasPrefix(refusal ?? "Codex refused this patch"))
        let call = fixture.events("tool_execution_start").last
        #expect((call?["args"] as? CodexFrame)?["path"] as? String == path)
    }

    @Test func aPatchThatAppliedHasOneRow() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try fixture.send(bridge, "go", id: "p")
        try fixture.begin(bridge, turn: "t")
        try bridge.toolHook("k", ["hook_event_name": "PreToolUse", "tool_name": "apply_patch", "tool_use_id": "c",
                                  "tool_input": ["command": "*** Begin Patch\n*** Add File: a\n+x\n*** End Patch"]]) { _ in }
        try fixture.item(bridge, "item/completed", turn: "t", ["type": "fileChange", "id": "c", "status": "completed",
                                                             "changes": [["path": "a", "diff": "x\n", "kind": ["type": "add"]] as CodexFrame]])
        try fixture.complete(bridge, turn: "t")
        #expect(fixture.events("tool_execution_start").count == 1)
    }

    @Test(arguments: [("/bin/zsh -lc 'echo hi > a.txt'", "echo hi > a.txt"), ("/bin/bash -lc pwd", "pwd"),
                      (#"/bin/zsh -lc "echo 'a b' \$HOME \n""#, #"echo 'a b' $HOME \n"#),
                      (#"/bin/zsh -lc 'say '"'"'no'"'""#, "say 'no'"), ("git status", "git status"),
                      ("/bin/zsh -lc 'a' b", "/bin/zsh -lc 'a' b"), ("/bin/zsh -lc 'open", "/bin/zsh -lc 'open")])
    func aCommandReadsAsTheModelWroteIt(_ command: String, _ shown: String) {
        #expect(CodexBridge.script(of: command) == shown)
    }

    @Test func aMovedOrDeletedFileIsSaidInTheThread() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try fixture.send(bridge, "go", id: "p")
        try fixture.begin(bridge, turn: "t")
        try fixture.item(bridge, "item/completed", turn: "t", ["type": "fileChange", "id": "c", "status": "completed", "changes": [
            ["path": "/fixture/notes.txt", "diff": "@@ -1 +1 @@\n-a\n+b\n\n\nMoved to: moved.txt", "kind": ["type": "update", "move_path": "/fixture/moved.txt"]] as CodexFrame,
            ["path": "/fixture/gone.txt", "diff": "old file\n", "kind": ["type": "delete"]] as CodexFrame,
        ]])
        let calls = fixture.events("tool_execution_start").compactMap { $0["args"] as? CodexFrame }
        #expect(calls.map { $0["path"] as? String } == ["/fixture/moved.txt", "/fixture/gone.txt"])
        #expect((calls.last?["edits"] as? [[String: String]]) == [["oldText": "old file", "newText": ""]])
        let said = fixture.messages.filter { $0["customType"] as? String == "shepherd.codex" }.compactMap { $0["content"] as? String }
        #expect(said == ["Codex moved notes.txt to moved.txt.", "Codex deleted gone.txt."])
    }

    /// As Codex says them: a server error by name, and a dropped stream only while it was still retrying.
    @Test(arguments: [(nil, "internalServerError", CodexProblem.overloaded), ("responseStreamDisconnected", "other", .network),
                      (nil, "other", .other)] as [(String?, String, CodexProblem)])
    func aFailedTurnSaysWhatWentWrong(_ retried: String?, _ last: String, _ problem: CodexProblem) throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try fixture.send(bridge, "go", id: "p")
        try fixture.begin(bridge, turn: "t")
        if let retried {
            try bridge.receiveServer(["method": "error", "params": ["threadId": "native", "turnId": "t", "willRetry": true,
                                                                  "error": ["codexErrorInfo": [retried: CodexFrame()]] as CodexFrame] as CodexFrame])
        }
        try fixture.complete(bridge, turn: "t", status: "failed", info: last)
        #expect(fixture.messages.last?["errorMessage"] as? String == problem.message)
    }

    @Test func aBackgroundCommandsEndIsSaidAfterItsTurn() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try fixture.send(bridge, "go", id: "p")
        try fixture.begin(bridge, turn: "t")
        var item: CodexFrame = ["type": "commandExecution", "id": "c", "command": "/bin/zsh -lc 'sleep 15'", "processId": "7",
                                "status": "inProgress"]
        try fixture.item(bridge, "item/started", turn: "t", item)
        try fixture.complete(bridge, turn: "t")
        item["status"] = "completed"
        item["exitCode"] = 2
        try fixture.item(bridge, "item/completed", turn: "t", item)
        try fixture.item(bridge, "item/completed", turn: "t", item)
        let said = fixture.messages.filter { $0["customType"] as? String == "shepherd.codex" }.compactMap { $0["content"] as? String }
        #expect(said == ["The background command finished with exit code 2: sleep 15"])
    }

    /// A call saved with no result (an older build, or a torn pair) is stopped when the thread opens again.
    @Test func aCallLeftRunningByAnEndedAdapterIsStoppedWhenTheThreadOpensAgain() throws {
        let fixture = Fixture()
        let first = try fixture.open()
        try fixture.send(first, "go", id: "p")
        try fixture.begin(first, turn: "t")
        try fixture.item(first, "item/started", turn: "t", ["type": "commandExecution", "id": "c", "command": "sleep 60",
                                                           "status": "inProgress"])
        func reopen() throws {
            fixture.host.removeAll()
            let next = try fixture.bridge()
            try fixture.greet(next)
            try fixture.answer(next, "thread/resume", Fixture.opened("native"))
        }
        try reopen()
        let results = fixture.messages.filter { $0["role"] as? String == "toolResult" }
        #expect(results.map { $0["toolCallId"] as? String } == ["c"])
        #expect(results.first?["stopReason"] as? String == "aborted")
        try reopen()
        #expect(!fixture.messages.contains { $0["role"] as? String == "toolResult" })
    }

    /// Overlapping commands are saved where they start and read in completion order: the commentary sits between
    /// each call and its result, and the rows land where they end, live and saved alike.
    @Test func overlappingCallsSaveAtStartAndReadInCompletionOrder() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try fixture.send(bridge, "go", id: "p")
        try fixture.begin(bridge, turn: "t")
        try fixture.read(bridge, turn: "t")
        func tick() { fixture.time.addTimeInterval(1) }
        tick()
        try fixture.item(bridge, "item/started", turn: "t", ["type": "commandExecution", "id": "a",
                                                           "command": "/bin/zsh -lc 'python3 extract.py'", "status": "inProgress"])
        tick()
        try bridge.receiveServer(["method": "item/agentMessage/delta",
                                  "params": ["threadId": "native", "turnId": "t", "itemId": "m", "delta": "Working on it."] as CodexFrame])
        tick()
        try fixture.item(bridge, "item/started", turn: "t", ["type": "commandExecution", "id": "b",
                                                           "command": "/bin/zsh -lc 'ls -la'", "status": "inProgress"])
        tick()
        try fixture.item(bridge, "item/completed", turn: "t", ["type": "commandExecution", "id": "b", "command": "ls -la",
                                                             "status": "completed", "exitCode": 0, "aggregatedOutput": "total 8\nb-marker"])
        tick()
        try fixture.item(bridge, "item/completed", turn: "t", ["type": "commandExecution", "id": "a", "command": "python3 extract.py",
                                                             "status": "completed", "exitCode": 0, "aggregatedOutput": "extracted\na-marker"])
        try fixture.complete(bridge, turn: "t")
        let saved = bridge.conversation.transcript.lines.compactMap {
            try? JSONSerialization.jsonObject(with: $0) as? CodexFrame
        }
        #expect(saved.map { $0["role"] as? String } == ["user", "assistant", "assistant", "assistant", "toolResult", "toolResult"])
        #expect(saved.compactMap { $0["toolCallId"] as? String } == ["b", "a"], "the second command ends, and is saved, first")
        let calls = saved.compactMap { ($0["content"] as? [CodexFrame])?.first }
            .filter { $0["type"] as? String == "toolCall" }
        #expect(calls.map { $0["id"] as? String } == ["a", "b"], "each call is saved where it starts")
        let order = fixture.host.compactMap { frame -> String? in
            switch frame["type"] as? String {
            case "tool_execution_start": return "start:\(frame["toolCallId"] as? String ?? "?")"
            case "message_end":
                let message = frame["message"] as? CodexFrame
                guard message?["role"] as? String == "assistant",
                      let block = (message?["content"] as? [CodexFrame])?.first,
                      block["type"] as? String == "toolCall" else { return nil }
                return "call:\(block["id"] as? String ?? "?")"
            default: return nil
            }
        }
        #expect(order == ["call:a", "start:a", "call:b", "start:b"],
                "each call is saved where it starts, then shows live")
        for frames in [fixture.messages, saved] {
            let messages = try JSONDecoder().decode([RPCMessage].self, from: JSONSerialization.data(withJSONObject: frames))
            let rows = RPCThreadState.projectHistory(messages)
            let tools = rows.filter { $0.role == "toolResult" }
            #expect(tools.map(\.toolCallID) == ["b", "a"])
            #expect(tools.map(\.entryID) == ["t:b", "t:a"])
            #expect(tools.map(\.isError) == [false, false])
            #expect(tools.compactMap(\.argumentsText).joined(separator: "\n").contains("extract.py"))
            #expect(tools.compactMap(\.argumentsText).joined(separator: "\n").contains("ls -la"))
            let presentation = nativeTurnPresentation(rows, live: false)
            guard presentation.items.count == 3, case .steer(_, "go", _, _, _) = presentation.items[0],
                  case .prose(_, "Working on it.", _) = presentation.items[1],
                  case .activity(_, let bursts) = presentation.items[2] else {
                Issue.record("Expected the prompt, the commentary, then both commands as one activity")
                continue
            }
            #expect(bursts.flatMap(\.calls).map(\.id) == ["b", "a"])
            #expect(bursts.flatMap(\.calls).map(\.output) == ["total 8\nb-marker", "extracted\na-marker"])
        }
    }

    /// A call is durable the moment it starts: the transcript file holds its record, with its original arguments
    /// and start, before it ends — so a crash loses neither the call nor what it was asked.
    @Test func aStartedCallIsOnDiskBeforeItEnds() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try fixture.send(bridge, "go", id: "p")
        try fixture.begin(bridge, turn: "t")
        try fixture.read(bridge, turn: "t")
        try fixture.item(bridge, "item/started", turn: "t", ["type": "commandExecution", "id": "a",
                                                           "command": "/bin/zsh -lc 'python3 extract.py'", "status": "inProgress"])
        // No completion, no cleanup: what the file holds now is what a crash would leave.
        let lines = try Data(contentsOf: bridge.conversation.transcript.file).split(separator: 10).compactMap {
            try? JSONSerialization.jsonObject(with: $0) as? CodexFrame
        }
        #expect(lines.map { $0["role"] as? String } == ["user", "assistant"])
        let call = try #require((lines.last?["content"] as? [CodexFrame])?.first)
        #expect(call["type"] as? String == "toolCall")
        #expect(call["id"] as? String == "a")
        // `script(of:)` saves the command as the model wrote it, without Codex's shell wrapper.
        #expect((call["arguments"] as? CodexFrame)?["command"] as? String == "python3 extract.py")
        let times = lines.compactMap { $0["timestamp"] as? Double }
        #expect(times.count == 2 && times[1] >= times[0])
    }

    /// The process dies with calls running and no cleanup: reopening heals each once — no call lost, none doubled,
    /// and a second reopen writes nothing more.
    @Test func callsRunningWhenTheProcessDiesReopenWithoutLossOrDuplicates() throws {
        let fixture = Fixture()
        let first = try fixture.open()
        try fixture.send(first, "go", id: "p")
        try fixture.begin(first, turn: "t")
        try fixture.read(first, turn: "t")
        try fixture.item(first, "item/started", turn: "t", ["type": "commandExecution", "id": "a",
                                                          "command": "sleep 60", "status": "inProgress"])
        try fixture.item(first, "item/started", turn: "t", ["type": "commandExecution", "id": "b",
                                                          "command": "sleep 61", "status": "inProgress"])
        // The process dies here: no completions, no disconnect, no exit save — `first` is abandoned undriven.
        let file = first.conversation.transcript.file
        func transcript() throws -> [CodexFrame] {
            try Data(contentsOf: file).split(separator: 10).compactMap {
                try? JSONSerialization.jsonObject(with: $0) as? CodexFrame
            }
        }
        fixture.host.removeAll()
        _ = try fixture.resume()
        let lines = try transcript()
        #expect(lines.map { $0["role"] as? String } == ["user", "assistant", "assistant", "toolResult", "toolResult"])
        let calls = lines.compactMap { ($0["content"] as? [CodexFrame])?.first }
            .filter { $0["type"] as? String == "toolCall" }
        #expect(calls.map { $0["id"] as? String } == ["a", "b"])
        let results = lines.filter { $0["role"] as? String == "toolResult" }
        #expect(results.map { $0["toolCallId"] as? String } == ["a", "b"])
        #expect(results.allSatisfy { $0["stopReason"] as? String == "aborted" })
        let bytes = try Data(contentsOf: file)
        _ = try fixture.resume()
        #expect(try Data(contentsOf: file) == bytes, "a second reopen writes nothing more")
    }

    /// Reverse completion reopens without loss or duplication: the replay reads B then A with their outputs, B's
    /// picture still attached once and still fetchable by hash, and a clean reopen writes nothing more.
    @Test func reverseCompletionReopensWithOutputsAndImagesIntact() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try fixture.send(bridge, "go", id: "p")
        try fixture.begin(bridge, turn: "t")
        try fixture.read(bridge, turn: "t")
        try fixture.item(bridge, "item/started", turn: "t", ["type": "commandExecution", "id": "a",
                                                           "command": "sleep 60", "status": "inProgress"])
        let base64 = Self.png().base64EncodedString()
        try fixture.item(bridge, "item/started", turn: "t", ["type": "mcpToolCall", "id": "b", "server": "shepherd",
                                                           "tool": "get_window_state", "status": "inProgress",
                                                           "arguments": ["app": "Safari"]])
        try fixture.item(bridge, "item/completed", turn: "t", ["type": "mcpToolCall", "id": "b", "server": "shepherd",
                                                             "tool": "get_window_state", "status": "completed",
                                                             "arguments": ["app": "Safari"],
                                                             "result": ["content": [["type": "text", "text": "window"],
                                                                                     ["type": "image", "mimeType": "image/png",
                                                                                      "data": base64]]]])
        try fixture.item(bridge, "item/completed", turn: "t", ["type": "commandExecution", "id": "a",
                                                             "command": "sleep 60", "status": "completed",
                                                             "aggregatedOutput": "slept"])
        try fixture.complete(bridge, turn: "t")
        let file = bridge.conversation.transcript.file
        let bytes = try Data(contentsOf: file)
        let reopened = try fixture.resume()
        #expect(try Data(contentsOf: file) == bytes, "a clean reopen writes nothing more")
        let messages = try bytes.split(separator: 10).map { try JSONDecoder().decode(RPCMessage.self, from: $0) }
        let rows = RPCThreadState.projectHistory(messages)
        let tools = rows.filter { $0.role == "toolResult" }
        #expect(tools.map(\.toolCallID) == ["b", "a"])
        #expect(tools.first?.blocks.compactMap(\.text).joined().contains("window") == true)
        #expect(tools.last?.blocks.compactMap(\.text).joined() == "slept")
        let result = try #require(messages.last { $0.role == "toolResult" && $0.toolCallId == "b" })
        let pictures = result.content.compactMap { block -> String? in
            if case .image(_, let data, _) = block { data } else { nil }
        }
        #expect(pictures == [base64])
        let hash = try #require(ThreadImages.inspect(mimeType: "image/png", base64: base64)?.meta.hash)
        try reopened.receiveHost(["type": "get_image", "id": "image", "sha256": hash])
        let reply = try #require(fixture.response("image")?["data"] as? CodexFrame)
        #expect(reply["mimeType"] as? String == "image/png" && reply["data"] as? String == base64)
    }
}
