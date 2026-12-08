import Testing
import ShepherdSessions
@testable import ShepherdApp

/// What Settings ▸ Pi ▸ From your pi says about what was copied: names and counts, never a value.
@Suite("Sign-in wording")
struct YourPiTextTests {
    /// Settings ▸ Pi ▸ Copied's rows: the instructions file pi picks with its lines and the
    /// others it reads, and names, never paths of Shepherd's home.
    @Test func theInstructionsRowNamesTheFilePiPicksAndSaysWhenThereIsNone() {
        var survey = YourPiSurvey(folder: "/u/.pi/agent")
        survey.copies = [YourPiCopy(kind: .instructions, name: "AGENTS.md", source: "/u/.pi/agent/AGENTS.md", destination: "AGENTS.md"),
                         YourPiCopy(kind: .instructions, name: "SYSTEM.md", source: "/u/.pi/agent/SYSTEM.md", destination: "SYSTEM.md")]
        survey.instructionLines = 38
        let row = YourPiText.instructions(survey)
        #expect(row.contains("AGENTS.md") && row.contains("38") && row.contains("SYSTEM.md"))
        #expect(!row.contains("/u/.pi"), "names, never paths")
        #expect(YourPiText.instructions(YourPiSurvey()).contains("None"))
        #expect(YourPiText.skills([]).contains("None"))
    }

    @Test func aLongListOfNamesStopsAtSixAndCountsTheRest() {
        let prompts = (1...8).map { YourPiCopy(kind: .prompts, name: "p\($0)", source: "/p\($0).md", destination: "prompts/p\($0).md") }
        let two = YourPiText.names(Array(prompts.prefix(2)), prefix: "/", none: "")
        #expect(two.contains("/p1") && two.contains("/p2") && !two.contains("more"))
        let all = YourPiText.names(prompts, prefix: "/", none: "")
        #expect(all.contains("/p6") && !all.contains("/p7") && all.contains("2 more"), "six are named and the other two counted")
    }

    @Test func anExtensionIsShownByItsPathUnderPisFolderNotShepherds() {
        let file = YourPiExtensionRow(copy: YourPiCopy(kind: .extensions, name: "gate", source: "/u/.pi/agent/extensions/gate.ts",
                                                       destination: "your-extensions/files/gate.ts"), on: true, summary: "Blocks force-pushes.")
        #expect(YourPiText.extensionPath(file) == "extensions/gate.ts")
        let folder = YourPiExtensionRow(copy: YourPiCopy(kind: .extensions, name: "web-search", source: "/u/.pi/agent/extensions/web-search",
                                                         destination: "your-extensions/files/web-search"))
        #expect(YourPiText.extensionPath(folder) == "extensions/web-search/")
        let package = YourPiExtensionRow(copy: YourPiCopy(kind: .extensions, name: "@acme/tools", source: "npm:@acme/tools@1.0.0",
                                                          destination: "your-extensions/npm/node_modules/@acme/tools"))
        #expect(YourPiText.extensionPath(package) == "npm:@acme/tools@1.0.0")
        #expect(![file, folder, package].map(YourPiText.extensionPath).contains { $0.contains("your-extensions") }, "never a path in Shepherd's home")
    }
}
