import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import Testing
@testable import ShepherdApp
@testable import ShepherdSidebar

/// Deleting and importing designs as values (DesignLifecycleStates): each menu's items where it
/// opens, what each dialog and toast says, the importing card, and Remove from Recents.
@Suite("Design lifecycle words")
@MainActor
struct DesignLifecycleWordsTests {
    // MARK: Menus

    @Test(arguments: [
        (DesignMenuContext.card, [DesignMenuAction.open, .rename, .duplicate, .export]),
        (.recents, [.open, .rename, .duplicate, .export, .removeFromRecents]),
        (.toolbar, [.rename, .duplicate, .export, .showSystem]),
    ])
    func eachPlaceHasItsItemsThenDelete(_ context: DesignMenuContext, _ main: [DesignMenuAction]) {
        let menu = DesignMenu.design(context, hasSystem: true)
        #expect(menu.sections.count == 2)
        #expect(menu.sections[0].map(\.action) == main)
        #expect(menu.sections[1].map(\.action) == [.delete])
        #expect(menu.sections[1][0].destructive && menu.sections[1][0].title == "Delete Design…")
        #expect(menu.items.filter(\.destructive).count == 1, "Delete is the only red thing")
    }

    @Test func aDesignDrawnInNoSystemHasNoShowDesignSystem() {
        #expect(!DesignMenu.design(.toolbar, hasSystem: false).items.contains { $0.action == .showSystem })
    }

    /// A host's design: what the host does for this Mac, Delete off with why when it can't.
    @Test func aHostsDesignOffersWhatItsHostDoes() {
        let deletes = DesignMenu.design(.card, hasSystem: true, remote: "build-01", hostDeletes: true)
        #expect(deletes.items.map(\.action) == [.open, .rename, .export, .delete])
        #expect(deletes.items.last?.enabled == true)
        let lifecycle = DesignMenu.design(.recents, hasSystem: true, remote: "build-01", hostLifecycle: true)
        #expect(lifecycle.items.map(\.action) == [.open, .rename, .duplicate, .export, .removeFromRecents, .delete])
        let older = DesignMenu.design(.card, hasSystem: true, remote: "build-01", hostDeletes: false)
        let delete = try? #require(older.items.last)
        #expect(delete?.enabled == false && delete?.destructive == false)
        #expect(delete?.disabledReason?.hasPrefix("build-01 doesn’t delete designs") == true)
    }

    @Test func aSystemsMenuFollowsWhatItIs() {
        #expect(DesignMenu.system(name: "acme-web", builtIn: false, repo: "dashboard-web", building: false).sections.map { $0.map(\.title) }
            == [["Open", "Re-sync from dashboard-web", "Rename…", "Duplicate"], ["Delete Design System…"]])
        #expect(DesignMenu.system(name: "Checkout DS", builtIn: false, repo: nil, building: false).items.map(\.action)
            == [.open, .rename, .duplicateSystem, .deleteSystem])
        #expect(DesignMenu.system(name: "acme-mobile", builtIn: false, repo: "mobile-app", building: true).items.map(\.action)
            == [.open, .deleteSystem])
        let builtIn = DesignMenu.system(name: "Shepherd Design", builtIn: true, repo: nil, building: false)
        #expect(builtIn.items.map(\.title) == ["Open", "Duplicate as a New System", "Delete Design System…"])
        let delete = builtIn.items.last
        #expect(delete?.enabled == false, "Delete stays in the menu, off")
        #expect(delete?.disabledReason == "Shepherd Design is built into Shepherd. Duplicate it to make one you can change or delete.")
    }

    // MARK: Delete design

    @Test func theDeleteDialogSaysWhatGoesAndWhatStays() {
        let words = DeleteDesignWords(name: "Checkout funnel dashboard", boards: 4, versions: 23, comments: 2, system: "acme-web",
                                      agentWorking: false, drawing: 0)
        #expect(words.title.contains("Checkout funnel dashboard"))
        #expect(words.lines.map(\.role) == [.goes, .goes, .stays], "the design's boards and chat go; its system stays")
        #expect(words.lines[0].lead?.contains("4") == true && words.lines[0].text.contains("23") && words.lines[0].text.contains("2"),
                "the counts of what goes are said")
        #expect(words.lines[2].mono == "acme-web", "the system that stays is named")
        #expect(words.warning == nil, "nothing is drawing, so nothing is lost")
    }

    @Test func whileTheAgentDrawsTheDialogWarnsAndStopsIt() {
        let words = DeleteDesignWords(name: "Checkout funnel dashboard", boards: 4, versions: 23, comments: 2, system: nil,
                                      agentWorking: true, drawing: 2)
        #expect(words.warning == "The design agent is drawing 2 boards right now. Deleting stops it, and what it’s drawing is lost.")
        #expect(words.confirm == "Stop and delete")
        #expect(words.lines.count == 2, "a design drawn in no system names none")
        #expect(DeleteDesignWords(name: "x", boards: 1, versions: nil, comments: nil, system: nil, agentWorking: true, drawing: 0).warning
            == "The design agent is drawing right now. Deleting stops it, and what it’s drawing is lost.")
    }


    /// "Drawing 2 boards": the distinct boards the agent writes in the turn it is on, since the
    /// viewer's last message.
    @Test func theBoardsBeingDrawnAreThoseOfTheTurnUnderWay() {
        func write(_ path: String, _ id: String, tool: String = "board_write") -> NativeThreadMessage {
            NativeThreadMessage(entryID: id, role: "toolResult", blocks: [], toolName: tool, argumentsText: #"{"path":"\#(path)"}"#)
        }
        let messages = [write("A.dc.html", "1"), NativeThreadMessage(entryID: "u", role: "user", blocks: []),
                        write("B.dc.html", "2"), write("C.dc.html", "3", tool: "board_edit"), write("B.dc.html", "4", tool: "board_edit"),
                        NativeThreadMessage(entryID: "r", role: "toolResult", blocks: [], toolName: "design_read", argumentsText: "{}")]
        #expect(designBoardsDrawing(messages) == 2)
        #expect(designBoardsDrawing([]) == 0)
    }

    @Test func aBatchEditAndAnExtractionCountTheBoardsTheyNameAndAPieceIsOneToo() {
        func call(_ tool: String, _ args: String, _ id: String) -> NativeThreadMessage {
            NativeThreadMessage(entryID: id, role: "toolResult", blocks: [], toolName: tool, argumentsText: args)
        }
        let messages = [
            call("boards_edit", #"{"paths":["A.dc.html","B.dc.html"],"boards":[{"path":"C.dc.html","edits":[]}]}"#, "1"),
            call("board_extract", #"{"path":"A.dc.html","element":"A.dc.html#1:0","piece":"TopBar.dc.html"}"#, "2"),
            call("board_search", #"{"text":"x"}"#, "3"),
        ]
        #expect(designBoardsDrawing(messages) == 4)
    }

    // MARK: Delete design system

    @Test func theSystemDialogAnswersWhatBreaks() {
        let words = DeleteSystemWords(name: "acme-web", components: 9,
                                      usedBy: ["Checkout funnel dashboard", "Events explorer", "Onboarding flow"],
                                      repo: "dashboard-web", building: false)
        #expect(words.title.contains("acme-web") && words.message.contains("9"), "it names the system and its component count")
        let used = words.lines[0].lead.map { $0 + words.lines[0].text } ?? words.lines[0].text
        for design in ["Checkout funnel dashboard", "Events explorer", "Onboarding flow"] { #expect(used.contains(design), "\(design) breaks, so it is listed") }
        #expect(words.lines[1].mono == "dashboard-web", "the repo it was built from is named")
        #expect(words.lines[2].role == .note)
        #expect(words.messageMono == nil, "it isn't being built, so nothing is stopped")
    }

    @Test func aSystemStillBuildingStopsItsBuild() {
        let words = DeleteSystemWords(name: "acme-mobile", components: 0, usedBy: [], repo: "mobile-app", building: true)
        #expect(words.title.contains("acme-mobile") && words.messageMono == "mobile-app", "it names the build it stops")
        #expect(words.lines.count == 2, "no designs use it, so only the repo is mentioned")
        #expect(words.confirm != DeleteSystemWords(name: "x", components: 0, usedBy: [], repo: "r", building: false).confirm,
                "stopping a build changes what the button says")
    }

    // MARK: The toast

    @Test func theToastSaysWhatHappenedAndOffersTheWayBack() {
        let deleted = DesignToast(kind: .deleted(DesignDeletion(designID: DesignID(), name: "Checkout funnel dashboard", undoUntil: 0),
                                                 host: nil), name: "Checkout funnel dashboard")
        #expect(!deleted.isFailure && deleted.actionTitle == "Undo")
        #expect(deleted.words.before == "Deleted " && deleted.words.after == ".")
        let reason = DesignToast.remoteReason(host: "build-01", error: RemoteHostClientError.outcomeUnknown(message: "timed out"))
        #expect(reason == "build-01, where it’s saved, didn’t answer, so it’s back.")
        let failed = DesignToast(kind: .designFailed(DesignID(), host: UUID()), name: "Checkout funnel dashboard", reason: reason)
        #expect(failed.isFailure && failed.actionTitle == "Try again")
        #expect(failed.words.before + failed.name + failed.words.after
            == "Couldn’t delete Checkout funnel dashboard. build-01, where it’s saved, didn’t answer, so it’s back.")
    }

    // MARK: Import

    private static let preview = DesignImportPreview(file: "checkout-funnel.zip", title: "Checkout funnel", boards: 12, pages: 3,
                                                     systems: [.init(namespace: "checkout-ds", title: "Checkout DS", existing: "checkout-ds")],
                                                     origin: DesignImportOrigin(file: "checkout-funnel.zip", title: "Checkout funnel",
                                                                                stamp: nil, importedAt: 0))

    @Test func importingAgainNamesTheCopyAndTheOneThere() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        let imported = try #require(calendar.date(from: DateComponents(year: 2026, month: 9, day: 20, hour: 12)))
        let existing = Design(name: "Checkout funnel", createdAt: 1,
                              importedFrom: DesignImportOrigin(file: "checkout-funnel.zip", title: "Checkout funnel", stamp: nil,
                                                               importedAt: imported.timeIntervalSince1970 * 1000))
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 9, day: 26)))
        let words = ImportAgainWords(preview: Self.preview, existing: existing, copyName: "Checkout funnel 2", now: now, calendar: calendar)
        #expect(words.title.contains("Checkout funnel"))
        #expect(words.name == "Checkout funnel" && !words.date.isEmpty, "the design already imported, and the day it came over")
        #expect(words.copyName == "Checkout funnel 2", "the copy's name is the one the import would take")
        #expect(words.copyRest.contains("12") && words.copyRest.contains("3"), "the copy says its boards and pages")
        #expect(words.system == "Checkout DS", "the system it would use is named")
    }

    @Test func theImportingCardFollowsTheBoardsAsTheyLand() {
        var importing = DesignImporting(file: "checkout-funnel.zip")
        #expect(importing.shownTitle == "checkout-funnel")
        importing.apply(.boards(done: 7, of: 12, title: "Checkout funnel", system: "Checkout DS"))
        #expect(importing == DesignImporting(file: "checkout-funnel.zip", title: "Checkout funnel", done: 7, total: 12, system: "Checkout DS"))
        #expect(importing.shownTitle == "Checkout funnel")
    }

    /// The importing card goes first among Recent designs, and its system comes dashed after
    /// every system there is.
    @Test func anImportRunningGoesFirstWithItsSystemComing() {
        let design = Design(name: "Onboarding", createdAt: 1)
        let importing = DesignImporting(file: "checkout-funnel.zip", title: "Checkout funnel", done: 7, total: 12, system: "Checkout DS")
        let systems = [DesignSystemSummary(info: DesignSystemInfo(namespace: "acme-web", title: "acme-web", createdAt: 1)),
                       DesignSystemSummary(info: DesignSystemInfo(namespace: "shepherd-design", title: "Shepherd Design", createdAt: 0), builtIn: true)]
        let model = DesignsPageModel.make(designs: [design], spaces: [], firstBoards: [:], filter: "", selection: nil, now: Date(),
                                          systems: systems, importing: importing)
        #expect(model.rows.first?.map(\.id) == ["importing", design.id.rawValue])
        #expect(model.systems.map(\.name) == ["acme-web", "Shepherd Design", "Checkout DS"])
        let coming = model.systems.first { $0.dashed }
        #expect(coming?.name == "Checkout DS" && coming?.source == "Comes with Checkout funnel" && coming?.count == "after the boards")
        #expect(coming?.menu == nil)
    }



    @Test(arguments: [("checkout-funnel.zip", true), ("Checkout.ZIP", true), ("notes.txt", false), ("board.png", false)])
    func onlyAZipOrAFolderImports(_ name: String, _ accepted: Bool) {
        #expect(DesignImportSource.accepts(URL(fileURLWithPath: "/nowhere/\(name)")) == accepted)
    }

    // MARK: Remove from Recents

    @Test func aDesignRemovedFromRecentsHasNoRowUntilItChanges() {
        let space = Space(name: "web", path: "/tmp/web")
        let hidden = Design(name: "Checkout", createdAt: 1, lastActiveAt: 50, recentsHiddenAt: 60)
        let changed = Design(name: "Onboarding", createdAt: 1, lastActiveAt: 70, recentsHiddenAt: 60)
        let lists = SidebarDerivation.lists(SidebarSource(local: ShepherdState(spaces: [space], designs: [hidden, changed]), designs: true))
        #expect(lists.designs.map(\.id) == [.design(changed.id)])
    }
}
