import Foundation
import Testing
import ShepherdCore
@testable import ShepherdSessions
import ShepherdCore
import ShepherdTestKit
import ShepherdProtocol
@testable import ShepherdApp

/// "Found in conversations" matches only what was said: user and assistant text, never pi's
/// session header, system prompt, tool definitions, thinking, tool calls or results, or JSON keys.
@Suite("Palette content search")
struct PaletteContentSearchTests {
    /// A session as pi writes it (format 3): header, model and thinking changes, the system
    /// prompt with its sections and tools, then one turn with a tool call and its result.
    static let session = [
        #"{"type":"session","version":3,"id":"4b126b80","timestamp":"2026-09-25T09:14:43.634Z","cwd":"/tmp/project"}"#,
        #"{"type":"model_change","id":"b4fcc013","parentId":null,"timestamp":"2026-09-25T09:14:44.107Z","provider":"qa","modelId":"gemini-3.1-flash-lite"}"#,
        #"{"type":"thinking_level_change","id":"32f94e54","parentId":"b4fcc013","timestamp":"2026-09-25T09:14:44.107Z","thinkingLevel":"off"}"#,
        #"{"type":"message","id":"7b179801","parentId":"32f94e54","timestamp":"2026-09-25T09:14:44.141Z","message":{"role":"system","content":"","sections":{"preamble":"You are an expert coding assistant operating inside pi. You help users by reading files, executing commands, editing code, and writing new files.","tools":"<tools>\n- read: Read file contents\n- bash: Execute bash commands\n- edit: Make surgical edits to files\n</tools>"},"timestamp":1790327684119,"toolsAdded":[{"name":"read","description":"Read the contents of a file.","parameters":{"type":"object","required":["path"],"properties":{"path":{"type":"string","description":"Path to the file to read"}}}}]}}"#,
        #"{"type":"message","id":"3e4cd1f2","parentId":"7b179801","timestamp":"2026-09-25T09:14:44.142Z","message":{"role":"user","content":[{"type":"text","text":"Which marmalade recipe uses the zebra oranges?"}],"timestamp":1790327684119}}"#,
        #"{"type":"message","id":"36484b37","parentId":"3e4cd1f2","timestamp":"2026-09-25T09:14:45.708Z","message":{"role":"assistant","content":[{"type":"thinking","thinking":"Pondering the pantry inventory first."},{"type":"toolCall","id":"bash-1","name":"bash","arguments":{"command":"grep -ri cupboard recipes"}}],"api":"openai-completions","provider":"qa","model":"gemini-3.1-flash-lite","usage":{"input":4715,"output":18,"totalTokens":8747},"stopReason":"toolUse","timestamp":1790327684148}}"#,
        #"{"type":"message","id":"4b5a76c7","parentId":"36484b37","timestamp":"2026-09-25T09:16:26.871Z","message":{"role":"toolResult","toolCallId":"bash-1","toolName":"bash","content":[{"type":"text","text":"recipes/breakfast.md: seville cupboard jar"}],"details":{},"isError":false,"timestamp":1790327786871}}"#,
        #"{"type":"custom_message","id":"5c6d7e8f","parentId":"4b5a76c7","timestamp":"2026-09-25T09:16:27.000Z","customType":"shepherd-status","content":"widget refresh","display":false}"#,
        #"{"type":"message","id":"9a2c44c1","parentId":"5c6d7e8f","timestamp":"2026-09-25T09:16:26.882Z","message":{"role":"assistant","content":[{"type":"text","text":"The Seville marmalade in breakfast.md uses them; it needs a long, slow boil."}],"api":"openai-completions","provider":"qa","model":"gemini-3.1-flash-lite","stopReason":"stop","timestamp":1790327786882}}"#,
        #"{"type":"message","id":"a1b2c3d4","parentId":"9a2c44c1","timestamp":"2026-09-25T09:17:00.000Z","message":{"role":"user","content":"Thanks! Say \"hi there\" to the kitchen.","timestamp":1790327820000}}"#,
    ].joined(separator: "\n") + "\n"

    private func snippet(_ query: String, in lines: String = session) -> String? {
        PaletteContentSearch.snippet(for: query, inSessionLines: Data(lines.utf8))
    }

    @Test(arguments: [
        "new", "read", "edit", "file", "tools", "expert coding",   // system prompt and tool definitions
        "session", "gemini", "openai", "toolsAdded", "parentId",  // header, models, JSON keys
        "Pondering", "cupboard", "seville cupboard",              // thinking, a tool call, a tool result
        "widget refresh",                                         // an extension's hidden message
    ])
    func textPiWroteAroundTheConversationNeverMatches(query: String) {
        #expect(snippet(query) == nil)
    }

    @Test(arguments: [
        ("zebra", "…marmalade recipe uses the zebra oranges?"),
        ("SLOW BOIL", "…uses them; it needs a long, slow boil."),
        (#""hi there""#, #"Thanks! Say "hi there" to the kitchen."#),
    ])
    func userAndAssistantTextMatches(query: String, expected: String) {
        #expect(snippet(query) == expected)
    }

    @Test func theNewestMessageThatMatchesGivesTheSnippet() {
        #expect(snippet("marmalade") == "The Seville marmalade in breakfast.md uses them; it needs a…")
    }

    /// A design chat's message carries the viewer's screen fenced ahead of it for pi: only what
    /// they typed is searched.
    @Test func aDesignViewRecordFencedAheadOfAMessageNeverMatches() throws {
        let board = try #require(DesignElementID("A.dc.html#7:1/1/0"))
        let record = DesignViewRecord(visibleBoards: ["A.dc.html"], selectedBoards: ["A.dc.html"], selected: [board],
                                      selection: [.init(id: board, kind: .shape, label: "Checkout funnel")])
        let text = record.fenced(nonce: "0123456789ab") + "Make the funnel card taller"
        let message = #"{"type":"message","message":{"role":"user","content":[{"type":"text","text":\#(try jsonString(text))}]}}"#
        #expect(snippet("Checkout", in: message) == nil)
        #expect(snippet("design-data", in: message) == nil)
        #expect(snippet("funnel card", in: message) == "Make the funnel card taller")
    }

    /// A thread's message that hands it design references carries them fenced ahead of its words
    /// for pi: only what the user typed is searched, never the design's words.
    @Test func designReferencesFencedAheadOfAMessageNeverMatch() throws {
        let record = DesignReferenceRecord(ref: "shepherd-design-ref://local/d1/A.dc.html#2:0/1@4", design: "Checkout funnel",
                                           boardTitle: "A · Funnel first", elementLabel: "Pay now")
        let text = try #require(DesignReferenceFence.fenced([record], nonce: "0123456789ab")) + "Build the pay button\n\n1 design reference attached."
        let message = #"{"type":"message","message":{"role":"user","content":[{"type":"text","text":\#(try jsonString(text))}]}}"#
        for hidden in ["Checkout", "Funnel first", "Pay now", "design-ref", "shepherd-design-ref"] {
            #expect(snippet(hidden, in: message) == nil, "\(hidden) is the design's, not the user's")
        }
        #expect(snippet("pay button", in: message) == "Build the pay button 1 design reference attached.")
    }

    @Test func aSnippetIsOneLineCutAtWordsAroundTheMatch() throws {
        let text = "The first line of a long reply\nthat keeps going well past what fits, and then mentions quokka habitats somewhere in the middle before it goes on and on until the end of the message."
        let message = #"{"type":"message","message":{"role":"assistant","content":[{"type":"text","text":\#(try jsonString(text))}]}}"#
        let result = try #require(snippet("quokka", in: message))
        #expect(result == "…what fits, and then mentions quokka habitats somewhere in the middle before…")
    }

    @Test func onlyTheTailIsReadAndItsPartialFirstLineIsDropped() throws {
        let directory = try makeScratchDirectory("palette-search")
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("session.jsonl")
        let old = #"{"type":"message","message":{"role":"user","content":"an armadillo from long ago"}}"#
        let recent = #"{"type":"message","message":{"role":"user","content":"a pangolin just now"}}"#
        try Data((old + "\n" + recent + "\n").utf8).write(to: file)
        // The tail starts inside the older line, past "armadillo".
        let budget = recent.utf8.count + 12
        #expect(PaletteContentSearch.snippet(for: "pangolin", inSessionAt: file, tailBudget: budget) == "a pangolin just now")
        #expect(PaletteContentSearch.snippet(for: "long ago", inSessionAt: file, tailBudget: budget) == nil)
        #expect(PaletteContentSearch.snippet(for: "armadillo", inSessionAt: file, tailBudget: budget) == nil)
        #expect(PaletteContentSearch.snippet(for: "armadillo", inSessionAt: file) == "an armadillo from long ago")
    }

    /// A harness transcript line, as Kestrel and Muse write them: a bare message.
    private func bare(_ role: String, _ texts: String...) throws -> String {
        let message: [String: Any] = ["role": role, "content": texts.map { ["type": "text", "text": $0] }]
        return String(decoding: try JSONSerialization.data(withJSONObject: message, options: .withoutEscapingSlashes), as: UTF8.self)
    }

    private func search(_ query: String, in lines: [String], decoded: inout Int) -> String? {
        var count = 0
        let snippet = PaletteContentSearch.snippet(for: query, inSessionLines: Data(lines.joined(separator: "\n").utf8), reading: { line in
            count += 1
            return PaletteContentSearch.bareMessage(line)
        })
        decoded = count
        return snippet
    }

    @Test func aHarnessTranscriptDecodesOnlyTheLinesThatHoldTheQuery() throws {
        let filler = String(repeating: "noise ", count: 200)
        var lines = try (0..<200).map { try bare($0.isMultiple(of: 2) ? "toolResult" : "assistant", "\(filler)\($0)") }
        lines.insert(try bare("user", "an older quokka"), at: 20)
        lines.insert(try bare("assistant", "a newer quokka"), at: 120)
        var decoded = 0
        #expect(search("quokka", in: lines, decoded: &decoded) == "a newer quokka")
        #expect(decoded == 1)
        #expect(search("pangolin", in: lines, decoded: &decoded) == nil)
        #expect(decoded == 0)
    }

    @Test func aHarnessMatchOutsideWhatWasSaidGoesOnToAnOlderOne() throws {
        let lines = [
            try bare("user", "where is the quokka"),
            try bare("toolResult", "quokka.md"),
            #"{"role":"assistant","content":[{"type":"thinking","thinking":"quokka"},{"type":"toolCall","id":"1","name":"read","arguments":{"path":"quokka"}}]}"#,
        ]
        var decoded = 0
        #expect(search("quokka", in: lines, decoded: &decoded) == "where is the quokka")
        #expect(search("quokka.md", in: lines, decoded: &decoded) == nil)
    }

    @Test(arguments: ["docs/plan", "CAFÉ", #"say "hi""#, #"back\slash"#])
    func aHarnessQueryIsFoundAsTheWritersEscapeIt(query: String) throws {
        let lines = [try bare("user", #"Docs/Plan at the café: say "hi" to back\slash"#)]
        var decoded = 0
        #expect(search(query, in: lines, decoded: &decoded) != nil)
    }

    /// Transcripts imported before Muse's writer kept `/` as it is still hold it as `\/`.
    @Test func aSlashIsFoundInALineThatEscapesIt() throws {
        let message: [String: Any] = ["role": "user", "content": [["type": "text", "text": "Start from docs/plan today"]]]
        let imported = String(decoding: try JSONSerialization.data(withJSONObject: message), as: UTF8.self)
        #expect(imported.contains(#"docs\/plan"#))
        let lines = [imported, try bare("assistant", "Reading src/main now")]
        var decoded = 0
        #expect(search("docs/plan", in: lines, decoded: &decoded) == "Start from docs/plan today")
        #expect(search("src/main", in: lines, decoded: &decoded) == "Reading src/main now")
        #expect(search("docs/other", in: lines, decoded: &decoded) == nil)
    }

    @Test func aConversationImportedIntoMuseKeepsItsSlashes() throws {
        let home = try makeScratchDirectory("palette-search")
        defer { try? FileManager.default.removeItem(at: home) }
        let seed = home.appendingPathComponent("seed.json")
        let message: [String: Any] = ["role": "user", "timestamp": 1.0, "content": [["type": "text", "text": "Start from docs/plan today"]]]
        try JSONSerialization.data(withJSONObject: ["messages": [message]]).write(to: seed)
        let history = try MuseHistory(home: home, session: "imported", seed: seed)
        try history.bind("native")
        let written = try String(contentsOf: history.file, encoding: .utf8)
        #expect(written.contains("docs/plan"))
        #expect(!written.contains(#"\/"#))
        #expect(KestrelSessionFile.snippet(for: "docs/plan", transcript: history.file) == "Start from docs/plan today")
    }

    @Test func aConversationMovedToCodexKeepsItsSlashesAndIsSearched() async throws {
        let home = try makeScratchDirectory("palette-search")
        defer { try? FileManager.default.removeItem(at: home) }
        let seed = home.appendingPathComponent("seed.json")
        let message: [String: Any] = ["role": "user", "timestamp": 1.0, "content": [["type": "text", "text": "Start from docs/plan today"]]]
        try JSONSerialization.data(withJSONObject: ["messages": [message]]).write(to: seed)
        let conversation = try CodexConversation(home: home, session: "imported", seed: seed)
        let written = try String(contentsOf: conversation.transcript.file, encoding: .utf8)
        #expect(!written.contains(#"\/"#))
        let agent = AgentID()
        let matches = await PaletteContentSearch.search(query: "docs/plan", agents: [(agent, "imported", "/work")],
                                                        sessionsRoot: home.appendingPathComponent("pi"), adapters: [(home, [agent])])
        #expect(matches.map(\.agentID) == [agent] && matches.first?.snippet == "Start from docs/plan today")
    }

    @Test func aConversationMovedToAntigravityKeepsItsSlashesAndIsSearched() async throws {
        let home = try makeScratchDirectory("palette-search")
        defer { try? FileManager.default.removeItem(at: home) }
        let seed = home.appendingPathComponent("seed.json")
        let message: [String: Any] = ["role": "user", "timestamp": 1.0, "content": [["type": "text", "text": "Start from docs/plan today"]]]
        try JSONSerialization.data(withJSONObject: ["messages": [message]]).write(to: seed)
        let history = try AntigravityHistory(home: home, session: "imported", cwd: "/work", seed: seed)
        try history.bind("native")
        let written = try String(contentsOf: history.file, encoding: .utf8)
        #expect(!written.contains(#"\/"#))
        let agent = AgentID()
        let matches = await PaletteContentSearch.search(query: "docs/plan", agents: [(agent, "imported", "/work")],
                                                        sessionsRoot: home.appendingPathComponent("pi"), adapters: [(home, [agent])])
        #expect(matches.map(\.agentID) == [agent] && matches.first?.snippet == "Start from docs/plan today")
    }

    @Test func aHarnessMessagesBlocksAreReadAsOneWithoutItsFence() throws {
        var decoded = 0
        #expect(search("quokka", in: [try bare("assistant", "first block", "a quokka")], decoded: &decoded)
            == "first block a quokka")
        let record = DesignReferenceRecord(ref: "shepherd-design-ref://local/d1/A.dc.html#2:0/1@4", design: "Checkout funnel",
                                           boardTitle: "A", elementLabel: "Pay now")
        let text = try #require(DesignReferenceFence.fenced([record], nonce: "0123456789ab")) + "Build the pay button"
        let lines = [try bare("user", text)]
        #expect(search("Checkout", in: lines, decoded: &decoded) == nil)
        #expect(search("pay button", in: lines, decoded: &decoded) == "Build the pay button")
    }

    @Test func aHarnessTranscriptsTailDropsItsPartialFirstLine() throws {
        let directory = try makeScratchDirectory("palette-search")
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("session.harness-transcript")
        let old = try bare("user", "an armadillo from long ago")
        let recent = try bare("user", "a pangolin just now")
        try Data((old + "\n" + recent + "\n").utf8).write(to: file)
        let budget = recent.utf8.count + 12
        #expect(KestrelSessionFile.snippet(for: "pangolin", transcript: file, tailBudget: budget) == "a pangolin just now")
        #expect(KestrelSessionFile.snippet(for: "long ago", transcript: file, tailBudget: budget) == nil)
        #expect(KestrelSessionFile.snippet(for: "armadillo", transcript: file) == "an armadillo from long ago")
    }

    @Test func directoryDeduplicationUsesExactUTF8BytesDistinguishingNFCAndNFD() async throws {
        let root = try makeScratchDirectory("palette-utf8-bytes")
        defer { try? FileManager.default.removeItem(at: root) }
        let nfcDir = root.appendingPathComponent("dir-nfc", isDirectory: true)
        let nfdDir = root.appendingPathComponent("dir-nfd", isDirectory: true)
        try FileManager.default.createDirectory(at: nfcDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: nfdDir, withIntermediateDirectories: true)

        let nfcCwd = "/work/caf\u{00E9}"
        let nfdCwd = "/work/cafe\u{0301}"
        #expect(nfcCwd == nfdCwd, "Swift String equates NFC and NFD")
        #expect(Data(nfcCwd.utf8) != Data(nfdCwd.utf8), "raw UTF-8 bytes differ")

        let a1 = AgentID(), a2 = AgentID(), a3 = AgentID()
        let lineNFC = #"{"type":"message","message":{"role":"user","content":"match from nfc directory"}}"# + "\n"
        let lineNFD = #"{"type":"message","message":{"role":"user","content":"match from nfd directory"}}"# + "\n"
        try Data(lineNFC.utf8).write(to: nfcDir.appendingPathComponent("2026-12-01_s1.jsonl"))
        try Data(lineNFD.utf8).write(to: nfdDir.appendingPathComponent("2026-12-01_s2.jsonl"))
        try Data(lineNFC.utf8).write(to: nfcDir.appendingPathComponent("2026-12-01_s3.jsonl"))

        let resolvedBytes = Locked<[Data]>([])
        let matches = await PaletteContentSearch.search(
            query: "match from",
            agents: [(a1, "s1", nfcCwd), (a2, "s2", nfdCwd), (a3, "s3", nfcCwd)],
            sessionsRoot: root,
            resolveDirectory: { cwd, _ in
                let bytes = Data(cwd.utf8)
                resolvedBytes.withValue { $0.append(bytes) }
                return bytes == Data(nfcCwd.utf8) ? nfcDir : nfdDir
            }
        )
        #expect(resolvedBytes.current == [Data(nfcCwd.utf8), Data(nfdCwd.utf8)],
                "distinct UTF-8 bytes resolve separately; identical bytes reuse cached resolution")
        #expect(matches.map(\.agentID) == [a1, a2, a3])
        #expect(matches.map(\.snippet) == ["match from nfc directory", "match from nfd directory", "match from nfc directory"])
    }

    @Test func asciiQueriesMatchUnicodeCaseAndLigatureFoldingsAcrossMixedLines() throws {
        let lines = [
            #"{"type":"message","message":{"role":"user","content":"Old ascii strasse line"}}"#,
            #"{"type":"message","message":{"role":"assistant","content":"Meet at Friedrichstraße tomorrow"}}"#,
            #"{"type":"message","message":{"role":"user","content":"Temperature is 300 Kelvin today"}}"#,
            #"{"type":"message","message":{"role":"assistant","content":"Check the ﬁle header carefully"}}"#,
        ].joined(separator: "\n") + "\n"

        #expect(snippet("STRASSE", in: lines) == "Meet at Friedrichstraße tomorrow", "newest Unicode match wins over older ASCII line")
        #expect(snippet("kelvin", in: lines) == "Temperature is 300 Kelvin today")
        #expect(snippet("file", in: lines) == "Check the ﬁle header carefully")
    }

    @Test func parallelSearchPreservesAgentOrderAndMixedQueries() async throws {
        let root = try makeScratchDirectory("palette-parallel")
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = PiSessionFile.projectDirectory(forCwd: "/work", sessionsRoot: root)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var targets: [(id: AgentID, piSessionID: String, cwd: String)] = []
        for i in 0..<12 {
            let id = AgentID()
            let sid = "sess-\(i)"
            targets.append((id, sid, "/work"))
            let body = i % 2 == 0 ? "Order check needle-\(i) café" : "Unrelated text \(i)"
            let line = #"{"type":"message","message":{"role":"user","content":\#(try jsonString(body))}}"# + "\n"
            try Data(line.utf8).write(to: directory.appendingPathComponent("2026-12-01_\(sid).jsonl"))
        }
        let expectedIDs = stride(from: 0, to: 12, by: 2).map { targets[$0].id }
        let asciiMatches = await PaletteContentSearch.search(query: "NEEDLE-", agents: targets, sessionsRoot: root)
        #expect(asciiMatches.map(\.agentID) == expectedIDs)
        let unicodeMatches = await PaletteContentSearch.search(query: "CAFÉ", agents: targets, sessionsRoot: root)
        #expect(unicodeMatches.map(\.agentID) == expectedIDs)
    }

    private func jsonString(_ text: String) throws -> String {
        String(decoding: try JSONEncoder().encode(text), as: UTF8.self)
    }
}
