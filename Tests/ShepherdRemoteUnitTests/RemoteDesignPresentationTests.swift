import CoreGraphics
import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdRemote

@Suite("A host's designs on the phone")
struct RemoteDesignPresentationTests {
    static let studio = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
    static let build = UUID(uuidString: "00000000-0000-4000-8000-000000000002")!
    static let space = Space(id: SpaceID(rawValue: "s1"), name: "dashboard-web", path: "/src/dashboard-web")
    static let agent = AgentID(rawValue: "designer")
    static let phone = DesignPath("A-phone.dc.html")!
    static let wide = DesignPath("A.dc.html")!

    /// Noon on Monday 22 September 2025, UTC.
    static let now = Date(timeIntervalSince1970: 1_758_542_400)
    static var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    static func ms(_ secondsAgo: Double) -> Double { (now.timeIntervalSince1970 - secondsAgo) * 1000 }

    static func design(_ id: String, _ name: String, system: String? = "acme-web", agent: AgentID? = nil, edited: Double,
                       boards: Int = 4, buildsSystem: Bool = false) -> Design {
        Design(id: DesignID(rawValue: id), name: name, agentID: agent, systemNamespace: system, createdAt: 0,
               lastActiveAt: edited, boardCount: boards, buildsSystem: buildsSystem)
    }

    static func summary(_ design: Design, boards: Int = 4) -> RemoteDesignSummary {
        RemoteDesignSummary(design: design, revision: 3, boardCount: boards, openComments: 0,
                            firstBoard: RemoteDesignFirstBoard(path: wide, sha256: String(repeating: "a", count: 64), width: 1280, height: 800))
    }

    static func system(_ namespace: String, title: String, builtIn: Bool = false, sources: [String] = []) -> DesignSystemSummary {
        DesignSystemSummary(info: DesignSystemInfo(namespace: namespace, title: title, createdAt: 0, spaceID: space.id, sources: sources),
                            builtIn: builtIn)
    }

    // MARK: Words

    @Test(arguments: [
        (10.0, "now"), (120, "2m"), (3_599, "59m"), (3 * 3_600, "3h"),
        (13 * 3_600, "Yesterday"), (3 * 86_400, "Fri"), (30 * 86_400, "Aug 23"),
    ] as [(Double, String)])
    func anAgeIsShort(_ secondsAgo: Double, _ text: String) {
        #expect(RemoteDesignPresentation.age(Self.ms(secondsAgo), now: Self.now, calendar: Self.utc) == text)
    }

    @Test func olderAgesKeepTheirFixedFormatAcrossTimeZonesAndCalendars() {
        // Characterize the previous POSIX DateFormatter output while replacing its per-tile allocation.
        for zone in ["America/Los_Angeles", "Pacific/Kiritimati", "Asia/Kathmandu"] {
            for identifier in [Calendar.Identifier.gregorian, .buddhist, .islamicUmmAlQura] {
                var calendar = Calendar(identifier: identifier)
                calendar.timeZone = TimeZone(identifier: zone)!
                for (seconds, format) in [(3.0 * 86_400, "EEE"), (30.0 * 86_400, "MMM d")] {
                    let date = Self.now.addingTimeInterval(-seconds)
                    let previous = DateFormatter()
                    previous.locale = Locale(identifier: "en_US_POSIX")
                    previous.timeZone = calendar.timeZone
                    previous.dateFormat = format
                    #expect(RemoteDesignPresentation.age(date.timeIntervalSince1970 * 1000, now: Self.now, calendar: calendar)
                            == previous.string(from: date))
                }
            }
        }
    }

    @Test func aTileSaysItsBoardsAndAgeOrThatItIsDrawing() {
        let edited = Self.ms(120)
        #expect(RemoteDesignPresentation.tileDetail(boards: 4, drawing: false, edited: edited, now: Self.now)
            .hasPrefix("4 boards · "))
        #expect(RemoteDesignPresentation.tileDetail(boards: 1, drawing: false, edited: edited, now: Self.now)
            .hasPrefix("1 board · "))
        let drawing = RemoteDesignPresentation.tileDetail(boards: 2, drawing: true, edited: edited, now: Self.now)
        #expect(drawing.hasPrefix("Drawing") && drawing.contains("2 boards") && !drawing.contains("2m"), "drawing replaces the age")
        #expect(RemoteDesignPresentation.recentsDetail(boards: 4).contains("4 boards"))
        #expect(!RemoteDesignPresentation.recentsDetail(boards: nil).contains("board"))
        let found = RemoteDesignPresentation.searchDetail(system: "acme-web", boards: 4)
        #expect(found.contains("acme-web") && found.contains("4 boards"))
    }

    @Test func aSystemNamesWhereItWasReadFrom() {
        let read = RemoteDesignPresentation.systemSource(Self.system("acme-web", title: "acme-web", sources: ["web/static/tokens.css"]),
                                                         project: "dashboard-web") ?? ""
        #expect(read.contains("dashboard-web") && read.contains("tokens.css") && !read.contains("web/static"), "the project and the file's name")
        let builtIn = RemoteDesignPresentation.systemSource(Self.system("shepherd-design", title: "Shepherd Design", builtIn: true), project: nil) ?? ""
        #expect(builtIn.contains("ShepherdUI Tokens"))
    }

    // MARK: The model

    @Test func designsListNewestFirstAcrossHostsWithTheirHostsNamed() {
        let studio = RemoteDesignsModel.Host(id: Self.studio, name: "Studio", listing: RemoteDesignListing(designs: [
            Self.summary(Self.design("d1", "Checkout funnel dashboard", edited: Self.ms(120))),
            Self.summary(Self.design("d2", "Events explorer", edited: Self.ms(86_400)), boards: 3),
        ], systems: [
            Self.system("shepherd-design", title: "Shepherd Design", builtIn: true),
            Self.system("acme-web", title: "acme-web", sources: ["tokens.css"]),
        ]), state: ShepherdState(spaces: [Self.space]))
        let build = RemoteDesignsModel.Host(id: Self.build, name: "build-01", listing: RemoteDesignListing(designs: [
            Self.summary(Self.design("d3", "Settings redesign", system: "shepherd-design", edited: Self.ms(3_600)), boards: 6),
        ], systems: []), state: ShepherdState())
        let model = RemoteDesignsModel(hosts: [studio, build], now: Self.now)
        #expect(model.available)
        #expect(model.tiles.map(\.name) == ["Checkout funnel dashboard", "Settings redesign", "Events explorer"])
        #expect(model.tiles.map(\.hostTag) == ["Studio", "build-01", "Studio"])
        #expect(model.tiles[1].ref == HostDesignRef(host: Self.build, design: DesignID(rawValue: "d3")))
        // The host's own systems first, then Shepherd Design.
        #expect(model.systems.map(\.name) == ["acme-web", "Shepherd Design"])
    }

    /// Two Macs of one fleet hold the same designs under the same IDs, and the same systems (`fleet.designs.v2`): each is one tile
    /// and one row. A Mac outside that sharing keeps its own, even a system of the same name.
    @Test func aFleetsDesignsAndSystemsAreListedOnceAcrossItsMacs() {
        let funnel = Self.design("d1", "Checkout funnel dashboard", edited: Self.ms(120))
        let fleetSystems = [Self.system("shepherd-design", title: "Shepherd Design", builtIn: true), Self.system("acme-web", title: "acme-web")]
        func mac(_ id: UUID, _ name: String, _ designs: [Design], sharing: Bool = true) -> RemoteDesignsModel.Host {
            RemoteDesignsModel.Host(id: id, name: name, listing: RemoteDesignListing(designs: designs.map { Self.summary($0) },
                                                                                     systems: fleetSystems),
                                    state: ShepherdState(designs: designs), sharesFleetDesigns: sharing)
        }
        let studio = mac(Self.studio, "Studio", [funnel]), horizon = mac(Self.build, "horizon", [funnel])
        let model = RemoteDesignsModel(hosts: [studio, horizon], now: Self.now)
        #expect(model.tiles.map(\.ref) == [HostDesignRef(host: Self.studio, design: funnel.id)])
        #expect(model.systems.map(\.host) == [Self.studio, Self.studio])

        let older = mac(Self.build, "build-01", [Self.design("d2", "Settings redesign", edited: Self.ms(60))], sharing: false)
        let mixed = RemoteDesignsModel(hosts: [studio, older], now: Self.now)
        #expect(mixed.tiles.map(\.name) == ["Settings redesign", "Checkout funnel dashboard"])
        #expect(mixed.systems.map(\.host) == [Self.studio, Self.studio, Self.build, Self.build])
    }

    @Test func aDesignWhoseAgentWorksIsDrawingAndASystemBuildIsNoTile() {
        let working = Agent(id: Self.agent, name: "Onboarding flow", spaceID: Self.space.id, tabID: TabID(rawValue: "t"), status: .working,
                            nameIsFinal: true, designID: DesignID(rawValue: "d1"))
        let drawn = Self.design("d1", "Onboarding flow", agent: Self.agent, edited: Self.ms(60), boards: 2)
        let build = Self.design("d2", "acme-web system", edited: Self.ms(30), buildsSystem: true)
        let host = RemoteDesignsModel.Host(id: Self.studio, name: "Studio",
                                           listing: RemoteDesignListing(designs: [Self.summary(drawn, boards: 2), Self.summary(build)], systems: []),
                                           state: ShepherdState(spaces: [Self.space], agents: [working], designs: [drawn, build]))
        let model = RemoteDesignsModel(hosts: [host], now: Self.now)
        #expect(model.tiles.map(\.name) == ["Onboarding flow"])
        #expect(model.tiles.first?.detail.hasPrefix("Drawing") == true && model.tiles.first?.detail.contains("2 boards") == true)
        #expect(model.tiles.first?.drawing == true)
        #expect(model.tiles.first?.hostTag == nil)
    }

    @Test func liveDesignStateWinsWithoutChangingListingFields() {
        let listed = Self.design("d1", "Old name", edited: Self.ms(120))
        var live = listed
        live.name = "Live name"
        live.boardCount = 99
        var duplicate = live
        duplicate.name = "Later duplicate"
        let fallback = Self.design("d2", "Listing only", edited: Self.ms(240))
        let host = RemoteDesignsModel.Host(id: Self.studio, name: "Studio", listing: RemoteDesignListing(
            designs: [Self.summary(listed, boards: 4), Self.summary(fallback)], systems: []),
            state: ShepherdState(designs: [live, duplicate]))
        let model = RemoteDesignsModel(hosts: [host], now: Self.now)
        #expect(model.tiles.map(\.name) == ["Live name", "Listing only"])
        #expect(model.tiles.first?.boards == 4)
        #expect(model.tiles.first?.revision == 3)
        #expect(model.tiles.first?.firstBoard?.path == Self.wide)
    }

    @Test func aHostThatHasNotListedYetIsNotNoDesigns() {
        let waiting = RemoteDesignsModel.Host(id: Self.studio, name: "Studio", listing: nil, state: ShepherdState())
        let before = RemoteDesignsModel(hosts: [waiting], now: Self.now)
        #expect(before.available && !before.listed && before.tiles.isEmpty)
        let empty = RemoteDesignsModel.Host(id: Self.studio, name: "Studio", listing: RemoteDesignListing(designs: [], systems: []), state: ShepherdState())
        #expect(RemoteDesignsModel(hosts: [empty], now: Self.now).listed)
    }

    @Test func noHostServingDesignsIsNoDesigns() {
        let model = RemoteDesignsModel(hosts: [], now: Self.now)
        #expect(!model.available)
    }

    // MARK: A board

    @Test func boardsGoInTheCanvasOrderThenTheRest() {
        let other = DesignPath("B.dc.html")!
        let index = DesignIndex(title: "Checkout", boards: [
            Self.wide: DesignIndex.Board(x: 0, y: 0, w: 1280, h: 800, title: "A · Funnel first"),
            Self.phone: DesignIndex.Board(x: 0, y: 0, w: 390, h: 844, title: " "),
            other: DesignIndex.Board(x: 0, y: 0, w: 1280, h: 800),
        ], order: [Self.phone, Self.wide])
        #expect(RemoteDesignPresentation.boards(index) == [Self.phone, Self.wide, other])
        #expect(RemoteDesignPresentation.label(Self.wide, in: index) == "A · Funnel first")
        #expect(RemoteDesignPresentation.label(Self.phone, in: index) == "A-phone")
        #expect(RemoteDesignPresentation.size(index.boards[Self.phone]!) == "390 × 844")
    }

    @Test func pagesFilterTheBoardsAndAChoiceTheCanvasLostFallsBackToItsOpeningPage() {
        let other = DesignPath("B.dc.html")!
        let index = DesignIndex(title: "Checkout", boards: [
            Self.wide: DesignIndex.Board(x: 0, y: 0, w: 1280, h: 800, page: "desktop"),
            Self.phone: DesignIndex.Board(x: 0, y: 0, w: 390, h: 844, page: "phone"),
            // A page the index doesn't have: the first page shows it, so nothing goes missing.
            other: DesignIndex.Board(x: 0, y: 0, w: 1280, h: 800, page: "gone"),
        ], order: [Self.wide, Self.phone, other], launch: .init(view: "canvas", page: "phone"),
           pages: [.init(id: "desktop", name: "Desktop"), .init(id: "phone", name: "")])
        #expect(RemoteDesignPresentation.pages(index).map(\.name) == ["Desktop", "phone"])
        #expect(RemoteDesignPresentation.page(nil, in: index) == "phone")
        #expect(RemoteDesignPresentation.page("desktop", in: index) == "desktop")
        #expect(RemoteDesignPresentation.page("deleted", in: index) == "phone")
        #expect(RemoteDesignPresentation.boards(index, page: "desktop") == [Self.wide, other])
        #expect(RemoteDesignPresentation.boards(index, page: "phone") == [Self.phone])
        let flat = DesignIndex(title: "Flat", boards: index.boards, order: index.order)
        #expect(RemoteDesignPresentation.page("desktop", in: flat) == nil)
        #expect(RemoteDesignPresentation.boards(flat, page: nil) == [Self.wide, Self.phone, other])
    }

    @Test(arguments: [
        (CGSize(width: 390, height: 844), CGSize(width: 390, height: 600), 600.0 / 844),
        (CGSize(width: 1280, height: 800), CGSize(width: 390, height: 600), 390.0 / 1280),
        (CGSize(width: 200, height: 100), CGSize(width: 390, height: 600), 1.0),
        (CGSize.zero, CGSize(width: 390, height: 600), 1.0),
    ] as [(CGSize, CGSize, Double)])
    func aBoardFitsItsSpaceAndNeverGrows(_ board: CGSize, _ space: CGSize, _ scale: Double) {
        #expect(abs(RemoteDesignPresentation.fit(board, in: space) - scale) < 0.0001)
    }

    /// MobileDesigns: a 1280pt board across a 170pt tile; a phone board's top, 90pt wide.
    @Test func aTileFitsAWideBoardAcrossAndShowsAPhoneBoardsTop() {
        let tile = CGSize(width: 170, height: 110)
        #expect(abs(RemoteDesignPresentation.tileScale(CGSize(width: 1280, height: 800), in: tile) - 170.0 / 1280) < 0.0001)
        #expect(abs(RemoteDesignPresentation.tileScale(CGSize(width: 390, height: 844), in: tile) - 90.0 / 390) < 0.0001)
    }

    @Test func aZoomAndAPanStayInBounds() {
        #expect(RemoteDesignPresentation.clampZoom(0.5) == 1)
        #expect(RemoteDesignPresentation.clampZoom(9) == 4)
        #expect(RemoteDesignPresentation.clampZoom(.nan) == 1)
        let space = CGSize(width: 300, height: 600)
        #expect(RemoteDesignPresentation.clampPan(CGSize(width: 500, height: -500), content: CGSize(width: 600, height: 700), space: space)
            == CGSize(width: 150, height: -50))
        #expect(RemoteDesignPresentation.clampPan(CGSize(width: 40, height: 40), content: CGSize(width: 200, height: 400), space: space)
            == .zero)
    }

    // MARK: Comments

    static func comment(_ number: Int, board: DesignPath = phone, resolved: Bool = false, replies: [DesignCommentReply] = [],
                        target: String? = "Steps list") -> DesignComment {
        DesignComment(number: number, board: board, tid: 5, path: [1, 0], label: "Steps", target: target, text: "Thicker bars",
                      createdAt: ms(30), replies: replies, resolvedAt: resolved ? ms(10) : nil)
    }

    @Test func aBoardsPinsAreItsOpenCommentsInOrder() {
        let comments = DesignComments(revision: 2, comments: [
            Self.comment(2), Self.comment(1), Self.comment(3, resolved: true), Self.comment(4, board: Self.wide),
        ])
        #expect(RemoteDesignPresentation.pins(comments, board: Self.phone).map(\.number) == [1, 2])
        #expect(RemoteDesignPresentation.pins(nil, board: Self.phone).isEmpty)
    }

    @Test func aCommentNamesWhatItIsOn() {
        #expect(RemoteDesignPresentation.target(Self.comment(2)) == "Steps list")
        #expect(RemoteDesignPresentation.target(Self.comment(1, target: nil)) == "Steps")
    }

    @Test func theViewRecordNamesTheBoardOnScreenAndThePickedElement() {
        let bare = RemoteDesignPresentation.viewRecord(board: Self.phone, picked: nil, kind: nil, label: nil)
        #expect(bare.visibleBoards == ["A-phone.dc.html"])
        #expect(bare.selected.isEmpty)
        #expect(bare.isValid)
        let element = DesignElementID(board: Self.phone.viewName, tid: 5, path: [1, 0])!
        let picked = RemoteDesignPresentation.viewRecord(board: Self.phone, picked: element, kind: .shape, label: "Steps")
        #expect(picked.selectedBoards == ["A-phone.dc.html"])
        #expect(picked.selected == [element])
        #expect(picked.selection.first?.label == "Steps")
        #expect(picked.isValid)
    }

    @Test func aChangeOnTheHostReloadsOrReopensTheBoardOnScreen() throws {
        let board = DesignIndex.Board(x: 0, y: 0, w: 390, h: 844)
        let index = DesignIndex(title: "t", boards: [Self.phone: board])
        let snapshot = DesignSnapshot(designID: DesignID(rawValue: "d"), revision: 1, index: index, boards: [Self.phone: "a"])
        let drawn = try #require(RemoteDrawnBoard(Self.phone, in: snapshot, dependencies: [Self.phone: ""]))
        #expect(drawn.update(to: drawn, booted: true, failed: false) == .keep)
        #expect(drawn.update(to: drawn, booted: false, failed: true) == .reopen)

        var edited = snapshot
        edited.boards[Self.phone] = "b"
        let rewritten = try #require(RemoteDrawnBoard(Self.phone, in: edited, dependencies: [Self.phone: ""]))
        #expect(drawn.update(to: rewritten, booted: true, failed: false) == .reload)
        #expect(drawn.update(to: rewritten, booted: false, failed: false) == .reopen)

        var tweaked = snapshot
        tweaked.index = try index.merging(DesignIndex.tweakPatch(Self.phone, ["rows": .number(7)]))
        let props = try #require(RemoteDrawnBoard(Self.phone, in: tweaked, dependencies: [Self.phone: ""]))
        #expect(drawn.update(to: props, booted: true, failed: false) == .reload)

        var taller = snapshot
        taller.index.boards[Self.phone]?.h = 900
        let resized = try #require(RemoteDrawnBoard(Self.phone, in: taller, dependencies: [Self.phone: ""]))
        #expect(drawn.update(to: resized, booted: true, failed: false) == .reopen)

        let restyled = try #require(RemoteDrawnBoard(Self.phone, in: snapshot, dependencies: [Self.phone: "css2"]))
        #expect(drawn.update(to: restyled, booted: true, failed: false) == .reopen)

        let unread = try #require(RemoteDrawnBoard(Self.phone, in: snapshot, dependencies: nil))
        #expect(drawn.update(to: unread, booted: true, failed: false) == .keep)
        #expect(unread.update(to: restyled, booted: true, failed: false) == .keep)
    }
}
