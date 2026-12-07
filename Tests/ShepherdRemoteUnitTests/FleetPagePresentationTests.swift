import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdRemote

/// The Fleet page's cards, summary, winner and footer from a snapshot and the weights.
@Suite("Fleet page presentation")
struct FleetPagePresentationTests {
    static let gib: UInt64 = 1 << 30
    static let here = UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!
    static let mini = UUID(uuidString: "00000000-0000-0000-0000-0000000000A2")!
    static let studio = UUID(uuidString: "00000000-0000-0000-0000-0000000000A3")!
    static let en = Locale(identifier: "en_GB")
    static var utc: Calendar { var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: "UTC")!; return calendar }

    /// FleetA's three Macs: a MacBook Pro on battery at 72% CPU, a Mac mini with room that lacks
    /// the muse CLI, and a Mac Studio that is asleep.
    static func snapshot(minis age: Double = 2, miniLink: FleetPeerStatus.Link = .connected, studioLink: FleetPeerStatus.Link = .offline) -> FleetSnapshot {
        FleetSnapshot(
            enabled: true, hostID: here, name: "MacBook Pro", port: 7434,
            peers: [FleetPeerStatus(hostID: mini, name: "Mac mini", pairedAt: 1, link: miniLink),
                    FleetPeerStatus(hostID: studio, name: "Mac Studio", pairedAt: 2, link: studioLink, lastSeen: 1_790_030_520_000)],
            macs: [
                FleetMacState(hostID: here, sample: FleetPressureSample(cpuUtilization: 0.72, cpuCount: 12, totalMemoryBytes: 36 * gib,
                                                                         availableMemoryBytes: UInt64(9.4 * Double(gib)), thermal: .fair, onBattery: true,
                                                                         batteryPercent: 41, activeAgents: 3), sampleAge: 1,
                              readiness: FleetReadinessReport(model: "MacBook Pro", chip: "M4 Pro", repos: ["shepherd", "payments-api", "web"])),
                FleetMacState(hostID: mini, sample: FleetPressureSample(cpuUtilization: 0.18, cpuCount: 14, totalMemoryBytes: 64 * gib,
                                                                         availableMemoryBytes: 41 * gib, activeAgents: 3), sampleAge: age,
                              readiness: FleetReadinessReport(model: "Mac mini", chip: "M4 Pro", missing: [FleetMissingTool(kind: .binary, name: "muse")],
                                                              repos: ["shepherd", "payments-api", "orders-svc"])),
                FleetMacState(hostID: studio, readiness: FleetReadinessReport(model: "Mac Studio", chip: "M3 Ultra", repos: ["shepherd", "ml-eval"])),
            ])
    }

    /// The Mac card says how the Mac is reached: its address and the kind of route, or that only the other Mac can dial.
    @Test func aConnectedMacSaysHowItIsReached() {
        var snapshot = Self.snapshot(studioLink: .connected)
        snapshot.peers[0].reach = FleetPeerReach(host: "10.77.20.10", kind: .lan)
        snapshot.peers[1].reach = FleetPeerReach(viaItsLink: true)
        let cards = Self.page(snapshot).cards
        #expect(cards[0].reach == nil)
        #expect(cards[1].reach?.contains("10.77.20.10") == true && cards[1].reach?.contains("LAN") == true)
        #expect(cards[2].reach?.contains("link to you") == true, "only the other Mac can dial, and the card says so")
        // Each route kind names the address and its own kind; an address with no kind is just the address.
        for (reach, kind) in [(FleetPeerReach(host: "100.101.102.103", kind: .tailscale), "Tailscale"),
                              (FleetPeerReach(host: "mac-mini.local", kind: .hostname), "name"),
                              (FleetPeerReach(host: "10.8.0.4", kind: .vpn), "VPN")] {
            let words = FleetPagePresentation.reachWords(reach)
            #expect(words?.contains(reach.host ?? "?") == true && words?.contains(kind) == true)
        }
        #expect(FleetPagePresentation.reachWords(FleetPeerReach(host: "10.0.0.2"))?.contains("10.0.0.2") == true)
        #expect(FleetPagePresentation.reachWords(FleetPeerReach()) == nil)
    }

    @Test func aMacThatIsNotLinkedOrNotAskedSaysNothingOfHowItIsReached() {
        #expect(Self.page().cards.allSatisfy { $0.reach == nil }, "a snapshot with no reach, as a client's view is")
        #expect(FleetPagePresentation.reachWords(nil) == nil)
    }

    static func page(_ snapshot: FleetSnapshot = snapshot(), weights: [UUID: FleetSendWeight] = [:], snapshotAge: TimeInterval = 0) -> FleetPage {
        FleetPagePresentation.make(snapshot: snapshot, weight: { weights[$0] ?? .normal }, snapshotAge: snapshotAge, locale: en, calendar: utc)
    }

    static func card(_ id: UUID, _ page: FleetPage) -> FleetMacCard { page.cards.first { $0.id == id }! }

    // MARK: Signals

    /// FleetA's Agents row.
    @Test func theAgentsRowSaysHowManyRunBuildsOrTestsAndHowManyWaitOnTheModel() {
        func words(_ working: Int, _ commands: Int?) -> String {
            FleetPagePresentation.agentsWords(FleetPressureSample(cpuUtilization: 0, cpuCount: 8, totalMemoryBytes: 100, availableMemoryBytes: 50, activeAgents: working, commandAgents: commands))
        }
        #expect(words(3, 2).contains("3 working") && words(3, 2).contains("2 running builds or tests"))
        #expect(words(3, 0).contains("3 working") && words(3, 0).contains("waiting on the model"))
        #expect(words(2, 1).contains("1 running a build or test") && !words(2, 1).contains("builds or tests"), "one is singular")
        #expect(words(3, nil).contains("3 working") && !words(3, nil).contains("model") && !words(3, nil).contains("running"), "an older Mac doesn't say")
        #expect(words(0, 0) == "None working")
    }

    @Test func aMacUnderMemoryPressureIsNotCountedAndItsMemoryReadsWarn() {
        var snapshot = Self.snapshot()
        snapshot.macs[1].sample?.memoryPressure = .warn
        let mini = Self.card(Self.mini, Self.page(snapshot))
        #expect(mini.room.text == "No room" && mini.room.tone == .bad && mini.memory?.tone == .warn)
        snapshot.macs[1].sample?.memoryPressure = .critical
        #expect(Self.card(Self.mini, Self.page(snapshot)).memory?.tone == .bad)
    }

    @Test func theCardShowsTheCurrentCpuWhileTheRoomUsesTheAverage() {
        var snapshot = Self.snapshot()
        // 72% right now on this Mac, but 20% over the minute: it counts as having plenty of room, and the card still says 72%.
        snapshot.macs[0].sample?.cpuAverage = 0.2
        let page = Self.page(snapshot)
        #expect(Self.card(Self.here, page).cpu?.text == "72%")
        let plain = Self.card(Self.here, Self.page())
        #expect(Self.card(Self.here, page).room.fraction > plain.room.fraction)
    }

    @Test func aLimitedProviderIsAStripWithItsCountdownAndHowManyWait() {
        var snapshot = Self.snapshot()
        snapshot.limits = [FleetLimitStatus(provider: "anthropic", seconds: 100, waiting: 3)]
        let strip = Self.page(snapshot).limits.first
        #expect(strip?.id == "anthropic" && strip?.waiting == "3 waiting")
        #expect(strip?.text.contains("Anthropic") == true && strip?.text.contains("1m 40s") == true)
        #expect(strip?.text.contains("Other models start now") == true, "one limited provider doesn't stop the rest")
        // The countdown goes on between snapshots, and the strip goes when the limit has lifted.
        #expect(Self.page(snapshot, snapshotAge: 60).limits.first?.text.contains("about 40s") == true)
        #expect(Self.page(snapshot, snapshotAge: 100).limits.isEmpty)
        snapshot.limits[0].waiting = 0
        #expect(Self.page(snapshot).limits.first?.waiting == nil)
        #expect(Self.page().limits.isEmpty)
    }

    @Test func severalLimitedProvidersEachGetAStripThatDoesNotPromiseTheRestStartNow() {
        var snapshot = Self.snapshot()
        snapshot.limits = [FleetLimitStatus(provider: "anthropic", seconds: 100), FleetLimitStatus(provider: "openai-codex", seconds: 30)]
        let strips = Self.page(snapshot).limits
        #expect(strips.map(\.id) == ["anthropic", "openai-codex"])
        #expect(strips.allSatisfy { !$0.text.contains("Other models start now") })
        #expect(strips[1].text.contains("OpenAI") && strips[1].text.contains("30s"))
    }

    // MARK: Cards

    @Test func theCardsAreThisMacThenEachPairedMacInOrder() {
        let page = Self.page()
        #expect(page.cards.map(\.name) == ["This Mac", "Mac mini", "Mac Studio"])
        #expect(page.cards.map(\.statusText) == ["This Mac", "Connected", "Asleep"])
        #expect(page.cards.map(\.isThisMac) == [true, false, false])
    }

    @Test func theMacWithTheMostRoomIsSaidToHaveIt() {
        let page = Self.page()
        let here = Self.card(Self.here, page), mini = Self.card(Self.mini, page)
        #expect(mini.room.text == "Most room" && mini.room.tone == .good && mini.room.fraction == 1)
        #expect(here.room.text == "Little room" && here.room.tone == .warn)
        #expect(here.room.fraction > 0 && here.room.fraction < 0.3, "its share of the best: \(here.room.fraction)")
    }

    @Test func aMacCountedAloneIsJudgedOnItsOwnNotAgainstNobody() {
        var snapshot = Self.snapshot()
        snapshot.peers = []
        snapshot.macs = [snapshot.macs[0]]
        // 28% of the CPU and 26% of the memory free: 7% of the Mac.
        #expect(Self.card(Self.here, Self.page(snapshot)).room.text == "Little room")
        snapshot.macs[0].sample?.cpuUtilization = 0.1
        snapshot.macs[0].sample?.availableMemoryBytes = 30 * Self.gib
        let roomy = Self.card(Self.here, Self.page(snapshot))
        #expect(roomy.room.text == "Room to spare" && roomy.room.tone == .good)
        #expect(Self.page(snapshot).nextGoesTo == "This Mac")
    }

    @Test func readingsAreWordedAsTheBoardDrawsThem() {
        let page = Self.page()
        let here = Self.card(Self.here, page), mini = Self.card(Self.mini, page)
        #expect(here.cpu?.text == "72%" && here.cpu?.tone == .warn)
        #expect(mini.cpu?.text == "18%" && mini.cpu?.tone == .good)
        #expect(here.memory?.text == "9.4 GB free" && mini.memory?.text == "41 GB free")
        #expect(abs((here.memory?.fraction ?? 0) - (1 - 9.4 / 36)) < 0.001, "memory's gauge is what is used")
        #expect(["41%", "warm", "counts half"].allSatisfy(here.power.text.contains) && here.power.tone == .warn)
        #expect(["Plugged in", "cool"].allSatisfy(mini.power.text.contains) && mini.power.tone == .primary)
        #expect(here.agents == "3 working" && mini.agents == "3 working")
        #expect(["MacBook Pro", "M4 Pro", "36 GB"].allSatisfy(here.hardware.contains) && ["Mac mini", "M4 Pro", "64 GB"].allSatisfy(mini.hardware.contains))
    }

    @Test func aMacsRepoTagsAreWhatItsReadinessListed() {
        let page = Self.page()
        #expect(Self.card(Self.mini, page).repos == ["shepherd", "payments-api", "orders-svc"])
        #expect(Self.card(Self.studio, page).repos == ["shepherd", "ml-eval"], "an asleep Mac keeps what it last said")
    }

    @Test func batteryOnlyHalvesWhenTheFleetCountsIt() {
        let counted = FleetPagePresentation.make(snapshot: Self.snapshot(), weight: { _ in .normal }, batteryCountsHalf: true)
        let notCounted = FleetPagePresentation.make(snapshot: Self.snapshot(), weight: { _ in .normal }, batteryCountsHalf: false)
        #expect(Self.card(Self.here, counted).power.text.hasSuffix("counts half"))
        #expect(!Self.card(Self.here, notCounted).power.text.contains("counts half"))
        #expect(Self.card(Self.here, notCounted).room.fraction > Self.card(Self.here, counted).room.fraction)
    }

    // MARK: Ready

    @Test func readyShowsFactsAndNoActionAndSaysEveryModelAndToolWhenNothingIsMissing() {
        let page = Self.page()
        #expect(Self.card(Self.here, page).ready == FleetLine(text: "Every model and tool", tone: .good))
        #expect(Self.card(Self.mini, page).ready == FleetLine(text: "muse CLI isn’t installed", tone: .warn))
    }

    @Test(arguments: [
        ([FleetMissingTool(kind: .xcode)], "Xcode isn’t installed"),
        ([FleetMissingTool(kind: .git)], "git isn’t installed"),
        ([FleetMissingTool(kind: .binary, name: "muse"), FleetMissingTool(kind: .xcode)], "muse CLI and Xcode aren’t installed"),
        ([FleetMissingTool(kind: .binary, name: "a"), FleetMissingTool(kind: .binary, name: "b"), FleetMissingTool(kind: .git)], "a CLI, b CLI and git aren’t installed"),
        ([FleetMissingTool(kind: .binary, name: "a"), FleetMissingTool(kind: .binary, name: "b"), FleetMissingTool(kind: .binary, name: "c"),
          FleetMissingTool(kind: .binary, name: "d"), FleetMissingTool(kind: .xcode)], "a CLI, b CLI and 3 more aren’t installed"),
    ] as [([FleetMissingTool], String)])
    func aMissingToolIsNamedAndNothingMore(missing: [FleetMissingTool], words: String) {
        #expect(FleetPagePresentation.missingText(missing) == words)
    }

    @Test func aMacThatHasntReportedYetSaysItIsChecking() {
        var snapshot = Self.snapshot()
        snapshot.macs.removeAll { $0.hostID == Self.mini }
        let mini = Self.card(Self.mini, Self.page(snapshot))
        #expect(mini.ready == FleetLine(text: "Checking…", tone: .tertiary))
        #expect(mini.cpu == nil && mini.agents == "—" && mini.room.text == "Not counted")
    }

    // MARK: Asleep, stale and skipped

    @Test func anAsleepMacIsNotCountedAndSaysWhenItWasSeen() {
        let studio = Self.card(Self.studio, Self.page())
        #expect(studio.status == .asleep && studio.canRetry)
        #expect(studio.room == FleetMetric(fraction: 0, text: "Not counted", tone: .tertiary))
        #expect(studio.cpu == nil && studio.memory == nil && studio.agents == "—")
        #expect(studio.power.text.contains("22:42") && studio.power.tone == .tertiary)
        #expect(studio.ready == FleetLine(text: "Catches up when it wakes", tone: .tertiary))
        #expect(studio.note?.contains("22:42") == true && studio.note?.contains("Nothing moves to another Mac") == true)
    }

    @Test func aMacNeverReachedIsOfflineNotAsleep() {
        var snapshot = Self.snapshot()
        snapshot.peers[1].lastSeen = nil
        let studio = Self.card(Self.studio, Self.page(snapshot))
        #expect(studio.statusText == "Offline" && studio.power.text == "Not seen yet")
        #expect(studio.note == "Not reachable yet. Nothing moves to another Mac.")
    }

    @Test func aSampleOlderThanFifteenSecondsIsNotShownOrCounted() {
        let stale = Self.card(Self.mini, Self.page(Self.snapshot(minis: 16)))
        #expect(stale.room.text == "Not counted" && stale.cpu == nil && stale.power.text == "Waiting for a reading")
        #expect(stale.statusText == "Connected", "the link is up; only the reading is old")
        let fresh = Self.card(Self.mini, Self.page(Self.snapshot(minis: 15)))
        #expect(fresh.cpu?.text == "18%")
    }

    @Test func aSnapshotHeldLongEnoughMakesItsSamplesStaleOnScreen() {
        // No new snapshot came: the device's own clock ages what it holds.
        let page = Self.page(Self.snapshot(minis: 10), snapshotAge: 15)
        #expect(Self.card(Self.mini, page).room.text == "Not counted")
        #expect(Self.card(Self.here, page).room.text == "Not counted", "This Mac's own sample ages the same way")
    }

    @Test func aMacAtItsCpuCeilingHasNoRoomButShowsItsNumbers() {
        var snapshot = Self.snapshot()
        snapshot.macs[1].sample?.cpuUtilization = 0.97
        let mini = Self.card(Self.mini, Self.page(snapshot))
        #expect(mini.room == FleetMetric(fraction: 0, text: "No room", tone: .bad))
        #expect(mini.cpu?.text == "97%" && mini.cpu?.tone == .bad)
    }

    @Test func aHotMacShowsItAndHasNoRoom() {
        var snapshot = Self.snapshot()
        snapshot.macs[1].sample?.thermal = .serious
        let mini = Self.card(Self.mini, Self.page(snapshot))
        #expect(mini.room.text == "No room" && mini.power.text.contains("hot") && mini.power.tone == .bad)
    }

    @Test func aConnectingMacIsShownAsConnectingAndNotCountedWithoutAReading() {
        var snapshot = Self.snapshot(miniLink: .connecting)
        snapshot.macs.removeAll { $0.hostID == Self.mini }
        let mini = Self.card(Self.mini, Self.page(snapshot))
        #expect(mini.statusText == "Connecting" && mini.status == .connecting && !mini.canRetry)
    }

    // MARK: Weights and the next Mac

    @Test func nextGoesToTheMacWithTheMostRoomAndNothingIsImpliedWhenNoneCounts() {
        #expect(Self.page().nextGoesTo == "Mac mini")
        var snapshot = Self.snapshot()
        snapshot.macs = []
        #expect(Self.page(snapshot).nextGoesTo == nil)
    }

    @Test func manualOnlyTakesAMacOutOfAutoButNotOffThePage() {
        let page = Self.page(weights: [Self.mini: .manualOnly])
        #expect(page.nextGoesTo == "This Mac")
        let mini = Self.card(Self.mini, page)
        #expect(mini.weight == .manualOnly && mini.room.text == "Not counted" && mini.cpu?.text == "18%")
        #expect(mini.weightLabel == "Send work to Mac mini")
    }

    @Test func preferCanTipAMacOverThisOneButLessOftenCanLoseIt() {
        let prefer = Self.page(weights: [Self.here: .prefer])
        let lessOften = Self.page(weights: [Self.mini: .lessOften])
        // Mini's score 14 * 0.82 * 0.64 / 4 = 1.84; this Mac's 12 * 0.28 * 0.26 / 4 / 2 = 0.109.
        #expect(prefer.nextGoesTo == "Mac mini", "1.5 on this Mac is nowhere near enough")
        #expect(lessOften.nextGoesTo == "Mac mini", "0.92 still clears the 1.5 margin over this Mac")
    }

    @Test func aBusyThisMacKeepsWorkUnlessThePeerClearsTheMargin() {
        // Two near equal Macs: no flapping.
        var snapshot = Self.snapshot()
        snapshot.macs[0].sample = FleetPressureSample(cpuUtilization: 0.2, cpuCount: 14, totalMemoryBytes: 64 * Self.gib, availableMemoryBytes: 40 * Self.gib, activeAgents: 3)
        snapshot.macs[1].sample?.availableMemoryBytes = 42 * Self.gib
        snapshot.macs[0].sampleAge = 1
        #expect(Self.page(snapshot).nextGoesTo == "This Mac")
    }

    // MARK: Header and footer

    @Test func theSummaryCountsMacsAsleepAndThreadsWorking() {
        #expect(["3 Macs", "1 asleep", "6 threads working"].allSatisfy(Self.page().summary.contains))
        var alone = Self.snapshot()
        alone.peers = []
        alone.macs = [alone.macs[0]]
        alone.macs[0].sample?.activeAgents = 1
        #expect(["1 Mac", "1 thread working"].allSatisfy(Self.page(alone).summary.contains) && !Self.page(alone).summary.contains("Macs"))
        alone.macs[0].sample?.activeAgents = 0
        #expect(Self.page(alone).summary.contains("no threads working"))
    }

    @Test func theFooterDrawsADotPerMacAndCountsTheAsleep() {
        let footer = Self.page().footer
        #expect(footer.dots == [.thisMac, .connected, .asleep])
        #expect(footer.detail == "1 asleep" && footer.paletteDetail == "1 asleep")
        #expect(footer.label.contains("3 Macs") && footer.label.contains("Mac Studio"), "VoiceOver names the Mac that is asleep")
    }

    @Test func theFooterSaysAllAwakeOrJustThisMacWhenNoneSleeps() {
        let awake = Self.page(Self.snapshot(studioLink: .connected)).footer
        #expect(awake.detail == "All awake" && awake.paletteDetail == nil && awake.label.contains("3 Macs") && !awake.label.contains("asleep"))
        var alone = Self.snapshot()
        alone.peers = []
        #expect(Self.page(alone).footer.detail == "Just this Mac")
    }

    @Test func aFleetThatIsOffDrawsNothing() {
        #expect(FleetPagePresentation.make(snapshot: FleetSnapshot(), weight: { _ in .normal }) == .empty)
        #expect(FleetPage.empty.cards.isEmpty)
    }

    @Test(arguments: [(UInt64(9.4 * 1_073_741_824), "9.4 GB"), (UInt64(10 * 1_073_741_824), "10 GB"), (UInt64(41 * 1_073_741_824), "41 GB"), (0, "0.0 GB")] as [(UInt64, String)])
    func memoryIsInBinaryGigabytesWithADecimalUnderTen(bytes: UInt64, text: String) {
        #expect(FleetPagePresentation.memory(bytes) == text)
    }

    // MARK: A phone or an iPad reads the page (`FleetViewer.client`)

    static func clientPage(_ snapshot: FleetSnapshot = snapshot(), weights: [UUID: FleetSendWeight] = [:]) -> FleetPage {
        FleetPagePresentation.make(snapshot: snapshot, weight: { weights[$0] ?? .normal }, viewer: .client, locale: en, calendar: utc)
    }

    @Test func aClientNamesTheMacItAskedAndHasNoThisMac() {
        let page = Self.clientPage()
        #expect(page.cards.map(\.name) == ["MacBook Pro", "Mac mini", "Mac Studio"])
        #expect(page.cards.map(\.statusText) == ["Connected", "Connected", "Asleep"])
        #expect(page.cards.allSatisfy { !$0.isThisMac })
        // The same derivations: nothing about room, readings or the next Mac changes for a client.
        let mac = Self.page()
        #expect(page.nextGoesTo == mac.nextGoesTo && page.summary == mac.summary)
        #expect(zip(page.cards, mac.cards).allSatisfy { $0.0.room == $0.1.room && $0.0.cpu == $0.1.cpu && $0.0.power == $0.1.power })
        #expect(page.cards[0].weightLabel == "Send work to MacBook Pro")
    }

    @Test func aClientsFooterNeverSaysThisMac() {
        #expect(Self.clientPage().footer.detail == "1 asleep" && Self.clientPage().footer.label.contains("Mac Studio"))
        var alone = Self.snapshot()
        alone.peers = []
        #expect(Self.clientPage(alone).footer.detail == "One Mac")
        #expect(Self.clientPage(Self.snapshot(studioLink: .connected)).footer.detail == "All awake")
    }

    @Test func aMacWithNoNameIsStillNamedForAClient() {
        var snapshot = Self.snapshot()
        snapshot.name = ""
        #expect(Self.clientPage(snapshot).cards[0].name == "Mac")
    }

    @Test func aClientTakesTheWeightsItIsGiven() {
        let page = Self.clientPage(weights: [Self.mini: .prefer, Self.studio: .manualOnly])
        #expect(page.cards.map(\.weight) == [.normal, .prefer, .manualOnly])
    }

    // MARK: Compact rows (FleetA-phone, DuoOpenFleet, DuoClosedFleet)

    @Test func theFactsLineOfARowIsWhatEachBoardDraws() {
        let page = Self.clientPage()
        let here = page.cards[0], mini = page.cards[1], studio = page.cards[2]
        // Which facts each board draws, not how they are joined.
        for fact in ["72%", "9.4 GB", "41%", "warm"] { #expect(here.facts(.phone).contains(fact), "\(fact)") }
        #expect(!here.facts(.phone).contains("working"))
        #expect(mini.facts(.phone).contains("18%") && mini.facts(.phone).contains("41 GB") && mini.facts(.phone).contains("plugged in"))
        #expect(here.facts(.duo).contains("3 working") && mini.facts(.duo).contains("3 working"))
        #expect(here.facts(.compact).contains("72%") && here.facts(.compact).contains("41%") && !here.facts(.compact).contains("GB"))
        #expect(mini.facts(.compact).contains("41 GB"), "a plugged-in Mac keeps its memory in the compact row")
        for style in [FleetFactsStyle.phone, .duo, .compact] { #expect(studio.facts(style).contains("22:42") && !studio.facts(style).contains("CPU")) }
    }

    @Test func aRowSaysWhatItKnowsOfAMacThatHasNoReadingOrWasNeverReached() {
        var snapshot = Self.snapshot(miniLink: .connecting)
        snapshot.macs.removeAll { $0.hostID == Self.mini }
        snapshot.peers[1].lastSeen = nil
        let page = Self.clientPage(snapshot)
        #expect(page.cards[1].facts(.phone) == "Waiting for a reading")
        #expect(page.cards[2].facts(.phone) == "not reached yet")
    }

    @Test func aRowDropsTheThreadsWorkingWhenNoneWorks() {
        var snapshot = Self.snapshot()
        snapshot.macs[1].sample?.activeAgents = 0
        #expect(Self.clientPage(snapshot).cards[1].facts(.duo) == "CPU 18% · 41 GB free · plugged in")
    }

    @Test func aRowsRoomWordAndLabelFollowTheMacsState() {
        let page = Self.clientPage()
        #expect(page.cards.map(\.rowRoom) == ["Little room", "Most room", "Asleep"])
        #expect(zip(page.cards, page.cards.map(\.rowLabel)).allSatisfy { $1.contains($0.name) && $1.localizedCaseInsensitiveContains($0.rowRoom) })
    }

    @Test func aBatteryMacWithNoPercentSaysOnBattery() {
        var snapshot = Self.snapshot()
        snapshot.macs[0].sample?.batteryPercent = nil
        snapshot.macs[0].sample?.thermal = .nominal
        let here = Self.clientPage(snapshot).cards[0]
        #expect(here.powerFact == "on battery" && here.facts(.compact).contains("on battery"))
    }

    // MARK: A device's list of Macs (`FleetDeviceList`)

    static let cfgHere = UUID(), cfgMini = UUID(), cfgStudio = UUID(), cfgIMac = UUID()

    static func held(_ studioLink: FleetHeldMac.Link = .offline) -> [FleetHeldMac] {
        [FleetHeldMac(configID: cfgHere, fleetID: here, name: "MacBook Pro", link: .connected),
         FleetHeldMac(configID: cfgMini, fleetID: mini, name: "Mac mini", link: .connected),
         FleetHeldMac(configID: cfgStudio, fleetID: studio, name: "Mac Studio", link: studioLink, lastSeen: Date(timeIntervalSince1970: 1_790_030_520))]
    }

    @Test func eachCardIsJoinedToThePairingThisDeviceHoldsWithThatMac() {
        let rows = FleetDeviceList.rows(page: Self.clientPage(), held: Self.held(), locale: Self.en, calendar: Self.utc)
        #expect(rows.map(\.card.name) == ["MacBook Pro", "Mac mini", "Mac Studio"])
        #expect(rows.map(\.held) == [Self.cfgHere, Self.cfgMini, Self.cfgStudio])
        #expect(rows.map(\.card.status) == [.connected, .connected, .asleep], "the fleet's own view of each Mac is kept")
    }

    @Test func aMacTheFleetToldThisDeviceAboutAndItNeverPairedWithCanNotBeForgotten() {
        let rows = FleetDeviceList.rows(page: Self.clientPage(), held: [Self.held()[0]], locale: Self.en, calendar: Self.utc)
        #expect(rows.map(\.held) == [Self.cfgHere, nil, nil])
        #expect(!rows[1].canRetry && !rows[2].canRetry, "nothing to retry without a pairing")
    }

    @Test func aHeldMacTheFleetDoesNotShowIsListedAsleepOrWaitingInTheSameList() {
        var snapshot = Self.snapshot()
        snapshot.peers = []
        snapshot.macs = [snapshot.macs[0]]
        let rows = FleetDeviceList.rows(page: Self.clientPage(snapshot), held: Self.held(), locale: Self.en, calendar: Self.utc)
        #expect(rows.map(\.card.name) == ["MacBook Pro", "Mac mini", "Mac Studio"])
        let mini = rows[1].card, studio = rows[2].card
        #expect(mini.status == .connected && mini.facts(.phone) == "Waiting for a reading" && mini.id == Self.mini)
        #expect(studio.status == .asleep && studio.statusText == "Asleep" && studio.facts(.phone) == "since 22:42" && studio.rowRoom == "Asleep")
        #expect(rows[2].canRetry && rows[2].held == Self.cfgStudio)
    }

    @Test func withNoFleetViewEveryHeldMacIsListedAndAMacNeverReachedIsOffline() {
        let held = [FleetHeldMac(configID: Self.cfgIMac, fleetID: nil, name: "iMac", link: .offline),
                    FleetHeldMac(configID: Self.cfgMini, fleetID: nil, name: "Mac mini", link: .connecting)]
        let rows = FleetDeviceList.rows(page: .empty, held: held, locale: Self.en, calendar: Self.utc)
        #expect(rows.map(\.card.name) == ["iMac", "Mac mini"] && rows.map(\.held) == [Self.cfgIMac, Self.cfgMini])
        #expect(rows[0].card.statusText == "Offline" && rows[0].card.facts(.phone) == "not reached yet")
        #expect(rows[1].card.status == .connecting && rows[1].card.statusText == "Connecting")
        #expect(rows.allSatisfy { !$0.card.takesWeight }, "a weight is a fleet setting; a Mac with no fleet id has none")
        #expect(rows.map(\.card.id) == [Self.cfgIMac, Self.cfgMini])
    }

    @Test func nothingHeldAndNothingReadIsNoRows() {
        #expect(FleetDeviceList.rows(page: .empty, held: []).isEmpty)
        #expect(FleetDeviceList.trail([]) == nil)
    }

    @Test func theTrailCountsMacsAndSleepersAndNeverSaysOffline() {
        let rows = FleetDeviceList.rows(page: Self.clientPage(), held: Self.held(), locale: Self.en, calendar: Self.utc)
        #expect(FleetDeviceList.trail(rows)?.contains("3 Macs") == true && FleetDeviceList.trail(rows)?.contains("1 asleep") == true)
        #expect(FleetDeviceList.trail(Array(rows.prefix(2))) == "2 Macs")
        #expect(FleetDeviceList.trail(Array(rows.prefix(1))) == "1 Mac")
        let unreached = FleetDeviceList.rows(page: .empty, held: [FleetHeldMac(configID: Self.cfgIMac, fleetID: nil, name: "iMac", link: .offline)])
        #expect(FleetDeviceList.trail(unreached)?.contains("1 Mac") == true && FleetDeviceList.trail(unreached)?.contains("1 asleep") == true)
        #expect(!(FleetDeviceList.trail(rows) ?? "").contains("offline"))
    }

    @Test func theSidebarFooterFollowsTheSameRows() {
        let rows = FleetDeviceList.rows(page: Self.clientPage(), held: Self.held(), locale: Self.en, calendar: Self.utc)
        let footer = FleetDeviceList.footer(rows)
        #expect(footer.detail == "1 asleep" && footer.asleepCount == 1 && footer.dots == [.connected, .connected, .asleep])
        #expect(footer.label.contains("3 Macs") && footer.label.contains("Mac Studio"))
        #expect(FleetDeviceList.footer(Array(rows.prefix(2))).detail == "All awake")
        #expect(FleetDeviceList.footer(Array(rows.prefix(1))).detail == "One Mac")
    }
}
