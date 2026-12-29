import Foundation
import Testing
import ShepherdCore

/// Where a dispatch goes: the table of skips, weights, battery, margin, named Macs and reason codes.
@Suite("Fleet placement")
struct FleetPlacementTests {
    static let here = UUID(), mini = UUID(), studio = UUID()

    static func mac(_ id: UUID, _ name: String, local: Bool = false, connected: Bool = true, repo: Bool? = true, lacks: [FleetPlacement.Lack] = [],
                    sample: FleetPressureSample? = FleetRoomTests.sample(), age: TimeInterval? = 1, weight: FleetSendWeight = .normal,
                    inFlight: Int = 0) -> FleetPlacement.Mac {
        FleetPlacement.Mac(hostID: id, name: name, isLocal: local, connected: connected, hasRepo: repo, lacks: lacks,
                           sample: sample, sampleAge: sample == nil ? nil : age, weight: weight, inFlight: inFlight)
    }

    static func busy(_ cpu: Double = 0.7, agents: Int = 4) -> FleetPressureSample { FleetRoomTests.sample(cpu: cpu, agents: agents) }

    static func placed(_ outcome: FleetPlacement.Outcome) -> (UUID, [FleetPlacementReason])? {
        if case .place(let id, let reasons) = outcome { return (id, reasons) }
        return nil
    }

    @Test func observedAvailabilityOnlyTipsCloseAutomaticChoices() throws {
        let now = Date()
        var history = FleetReliability.History()
        history.record(.unreachable, of: Self.mini, at: now.addingTimeInterval(-86400))
        history.record(.reachable, of: Self.mini, at: now)
        let mini = Self.mac(Self.mini, "Mini")
        let close = [mini, Self.mac(Self.studio, "Studio", sample: FleetRoomTests.sample(cpu: 0.05))]
        let normal = FleetPlacement.place(host: nil, macs: close)
        #expect(Self.placed(normal)?.0 == Self.mini)
        #expect(FleetPlacement.place(host: nil, macs: close, observed: (.init(), now)) == normal)
        let tipped = FleetPlacement.place(host: "Auto", macs: close, observed: (history, now))
        #expect(Self.placed(tipped)?.0 == Self.studio)
        #expect(Self.placed(tipped)?.1.first?.code == .observedAvailability)
        #expect(FleetPlacement.place(host: "Mini", macs: close, observed: (history, now)) ==
            .place(hostID: Self.mini, reasons: [.init(.named)]))
        let decisive = [mini, Self.mac(Self.studio, "Studio", sample: Self.busy())]
        #expect(FleetPlacement.place(host: nil, macs: decisive, observed: (history, now)) ==
            FleetPlacement.place(host: nil, macs: decisive))
        let local = [mini, Self.mac(Self.here, "Here", local: true, sample: FleetRoomTests.sample(cpu: 0.4))]
        #expect(Self.placed(FleetPlacement.place(host: nil, macs: local))?.0 == Self.mini)
        #expect(Self.placed(FleetPlacement.place(host: nil, macs: local, observed: (history, now)))?.0 == Self.here)
    }

    // MARK: Auto

    @Test func autoSendsWorkToAMacWithAtLeastTheMarginMoreRoom() throws {
        let macs = [Self.mac(Self.here, "MacBook Pro", local: true, sample: Self.busy()), Self.mac(Self.mini, "Mac mini")]
        let (id, reasons) = try #require(Self.placed(FleetPlacement.place(host: nil, macs: macs)))
        #expect(id == Self.mini)
        #expect(reasons.count == 1 && reasons[0].code == .mostRoom)
        #expect((reasons[0].ratio ?? 0) > FleetRoom.moveMargin, "the drawn \"3.4x the room\" is the winner's score over this Mac's")
    }

    /// Two Macs with the same threads: the one whose threads wait on the model has the room, and the log can say what the winner runs.
    @Test func autoPrefersTheMacWhoseThreadsWaitOnTheModelOverOneRunningBuilds() throws {
        let building = FleetRoomTests.sample(agents: 3, commands: 3), waiting = FleetRoomTests.sample(agents: 3, commands: 0)
        let macs = [Self.mac(Self.here, "MacBook Pro", local: true, sample: building), Self.mac(Self.mini, "Mac mini", sample: waiting)]
        let (id, reasons) = try #require(Self.placed(FleetPlacement.place(host: nil, macs: macs)))
        #expect(id == Self.mini && reasons.first?.commands == 0)
        // An older Mac says nothing of commands, so the reason doesn't either.
        let older = [Self.mac(Self.here, "MacBook Pro", local: true, sample: Self.busy()), Self.mac(Self.mini, "Mac mini")]
        #expect(Self.placed(FleetPlacement.place(host: nil, macs: older))?.1.first?.commands == nil)
    }

    @Test func aMacUnderMemoryPressureIsLeftOutAndTheLocalReasonSaysSo() throws {
        let squeezed = FleetRoomTests.sample(agents: 0, commands: nil, pressure: .warn)
        let macs = [Self.mac(Self.here, "MacBook Pro", local: true, sample: squeezed), Self.mac(Self.mini, "Mac mini")]
        let (id, reasons) = try #require(Self.placed(FleetPlacement.place(host: nil, macs: macs)))
        #expect(id == Self.mini && reasons.first == FleetPlacementReason(.localIneligible, skip: FleetRoom.Skip.memoryPressure.rawValue))
    }

    @Test func autoKeepsWorkHereUnlessTheBestPeerClearsTheMargin() throws {
        // 1.2x: a peer is ahead but not by 1.5x.
        let close = FleetRoomTests.sample(cpu: 0.0, agents: 1)
        let slightlyLess = FleetRoomTests.sample(cpu: 0.0, free: 40, agents: 1)
        let macs = [Self.mac(Self.here, "MacBook Pro", local: true, sample: slightlyLess), Self.mac(Self.mini, "Mac mini", sample: close)]
        let (id, reasons) = try #require(Self.placed(FleetPlacement.place(host: "auto", macs: macs)))
        #expect(id == Self.here)
        #expect(reasons.first?.code == .keptLocal && (reasons.first?.ratio ?? 0) > 1)
    }

    @Test func aMacThatIsTheOnlyOneWithRoomIsTheOnlyChoice() throws {
        let macs = [Self.mac(Self.here, "MacBook Pro", local: true, sample: Self.busy(0.97)), Self.mac(Self.mini, "Mac mini")]
        let (id, reasons) = try #require(Self.placed(FleetPlacement.place(host: nil, macs: macs)))
        #expect(id == Self.mini)
        #expect(reasons.map(\.code) == [.localIneligible, .onlyChoice])
        #expect(reasons[0].skip == FleetRoom.Skip.cpu.rawValue, "the margin doesn't apply when this Mac can't take it, and the code says why")
    }

    @Test(arguments: [
        ("stale", 20.0, nil as FleetThermal?, FleetRoom.Skip.stale),
        ("future", -9.0, nil, FleetRoom.Skip.future),
        ("serious", 1.0, FleetThermal.serious, FleetRoom.Skip.thermal),
    ])
    func aSkippedMacIsNeverPicked(_ name: String, _ age: TimeInterval, _ thermal: FleetThermal?, _ skip: FleetRoom.Skip) {
        let sample = FleetRoomTests.sample(thermal: thermal ?? .nominal)
        let macs = [Self.mac(Self.mini, "Mac mini", sample: sample, age: age)]
        #expect(FleetPlacement.place(host: nil, macs: macs) == .waitForRoom)
        #expect(FleetRoom.skip(sample, age: age) == skip)
    }

    @Test func memoryNearlyGoneAndManualOnlyLeaveAMacOut() {
        let lowMemory = FleetRoomTests.sample(free: 1)
        #expect(FleetPlacement.place(host: nil, macs: [Self.mac(Self.mini, "Mac mini", sample: lowMemory)]) == .waitForRoom)
        #expect(FleetPlacement.place(host: nil, macs: [Self.mac(Self.mini, "Mac mini", weight: .manualOnly)]) == .waitForRoom)
    }

    @Test func weightsReorderTheMacs() throws {
        let macs = [Self.mac(Self.mini, "Mac mini", weight: .lessOften), Self.mac(Self.studio, "Mac Studio", weight: .prefer)]
        #expect(try #require(Self.placed(FleetPlacement.place(host: nil, macs: macs))).0 == Self.studio)
    }

    @Test func aMacOnBatteryCountsHalfWhileTheFleetCountsIt() throws {
        let battery = FleetRoomTests.sample(battery: true)
        let macs = [Self.mac(Self.mini, "Mac mini", sample: battery), Self.mac(Self.studio, "Mac Studio", sample: FleetRoomTests.sample(free: 40))]
        #expect(try #require(Self.placed(FleetPlacement.place(host: nil, macs: macs, batteryCountsHalf: true))).0 == Self.studio)
        #expect(try #require(Self.placed(FleetPlacement.place(host: nil, macs: macs, batteryCountsHalf: false))).0 == Self.mini)
    }

    @Test func workInFlightToAMacCountsAsReservedRoom() throws {
        // Two dispatches in one moment must not stampede one Mac.
        let macs = [Self.mac(Self.mini, "Mac mini", inFlight: 3), Self.mac(Self.studio, "Mac Studio")]
        #expect(try #require(Self.placed(FleetPlacement.place(host: nil, macs: macs))).0 == Self.studio)
    }

    @Test func equalScoresKeepThisMacThenTheFirstListed() throws {
        let macs = [Self.mac(Self.mini, "Mac mini"), Self.mac(Self.here, "MacBook Pro", local: true), Self.mac(Self.studio, "Mac Studio")]
        #expect(try #require(Self.placed(FleetPlacement.place(host: nil, macs: macs))).0 == Self.here)
        let peers = [Self.mac(Self.mini, "Mac mini"), Self.mac(Self.studio, "Mac Studio")]
        #expect(try #require(Self.placed(FleetPlacement.place(host: nil, macs: peers))).0 == Self.mini)
    }

    @Test func aMacWithAMissingToolIsNeverCandidate() throws {
        let macs = [Self.mac(Self.studio, "Mac Studio", lacks: [.git]), Self.mac(Self.here, "MacBook Pro", local: true, sample: Self.busy())]
        #expect(try #require(Self.placed(FleetPlacement.place(host: nil, macs: macs))).0 == Self.here)
    }

    /// A loop's step skips a Mac on a Shepherd without `fleet.dispatch.loop.v1` (the sender marks it `loopSteps`): Auto keeps the step
    /// on a Mac that runs one even when the older Mac has more room, and naming the older Mac is refused with why, never rerouted.
    @Test func aLoopStepSkipsAMacThatCantRunOne() throws {
        let older = Self.mac(Self.mini, "Mac mini", lacks: [.loopSteps])
        let macs = [Self.mac(Self.here, "MacBook Pro", local: true, sample: Self.busy()), older, Self.mac(Self.studio, "Mac Studio", sample: Self.busy(0.5))]
        #expect(try #require(Self.placed(FleetPlacement.place(host: nil, macs: macs))).0 != Self.mini)
        #expect(FleetPlacement.place(host: "Mac mini", macs: macs) == .refuse(code: FleetDispatchCode.hostNotReady, detail: "a Shepherd that runs loop steps"))
    }

    @Test func aMacMissingOnlyAnMCPServersCommandStillTakesTheWorkNamedOrAuto() throws {
        let bear = Self.mac(Self.mini, "Mac mini", lacks: [.mcpCommand("bearcli")])
        #expect(bear.withoutCommands == ["bearcli"] && bear.problems(needsXcode: true).isEmpty)
        #expect(FleetPlacement.place(host: "Mac mini", macs: [bear]) == .place(hostID: Self.mini, reasons: [FleetPlacementReason(.named)]))
        // Auto counts it like any other Mac: with the most room, it wins.
        let macs = [Self.mac(Self.here, "MacBook Pro", local: true, sample: Self.busy()), bear]
        #expect(try #require(Self.placed(FleetPlacement.place(host: nil, macs: macs))).0 == Self.mini)
        // And it is the only choice when it is the only Mac.
        #expect(Self.placed(FleetPlacement.place(host: nil, macs: [bear]))?.0 == Self.mini)
    }

    @Test func aMacWithoutGitIsRefusedForEveryDispatch() {
        let noGit = Self.mac(Self.mini, "Mac mini", lacks: [.mcpCommand("bearcli"), .git])
        for needsXcode in [false, true] {
            #expect(FleetPlacement.place(host: "Mac mini", macs: [noGit], needsXcode: needsXcode) == .refuse(code: FleetDispatchCode.hostNotReady, detail: "git"))
            #expect(FleetPlacement.place(host: nil, macs: [noGit], needsXcode: needsXcode) == .refuse(code: FleetDispatchCode.hostNotReady, detail: "git"))
        }
    }

    @Test func aMacWithoutXcodeIsRefusedOnlyForARepositoryWithAnXcodeProject() throws {
        let noXcode = Self.mac(Self.mini, "Mac mini", lacks: [.xcode])
        #expect(FleetPlacement.place(host: "Mac mini", macs: [noXcode], needsXcode: false) == .place(hostID: Self.mini, reasons: [FleetPlacementReason(.named)]))
        #expect(Self.placed(FleetPlacement.place(host: nil, macs: [noXcode], needsXcode: false))?.0 == Self.mini)
        #expect(FleetPlacement.place(host: "Mac mini", macs: [noXcode], needsXcode: true) == .refuse(code: FleetDispatchCode.hostNotReady, detail: "Xcode"))
        // Auto leaves it out for the Xcode project and keeps the Mac that has Xcode.
        let macs = [noXcode, Self.mac(Self.studio, "Mac Studio", sample: Self.busy())]
        #expect(try #require(Self.placed(FleetPlacement.place(host: nil, macs: macs, needsXcode: true))).0 == Self.studio)
        #expect(try #require(Self.placed(FleetPlacement.place(host: nil, macs: macs, needsXcode: false))).0 == Self.mini)
    }

    @Test func aMacWithoutTheRepoClonesItFirstAndIsChosenOnlyByTheCloneMargin() throws {
        #expect(FleetPlacement.cloneMargin == FleetRoom.moveMargin, "the cost of a clone is the same clear margin work needs to leave this Mac")
        // This Mac scores 4.5, the Mac without the repo 9: twice the room, but the clone counts for 1.5x of it, so 6 is not 1.5x of 4.5.
        let close = [Self.mac(Self.here, "MacBook Pro", local: true, sample: FleetRoomTests.sample(agents: 1)), Self.mac(Self.mini, "Mac mini", repo: false)]
        let (stayed, why) = try #require(Self.placed(FleetPlacement.place(host: nil, macs: close)))
        #expect(stayed == Self.here && why == [FleetPlacementReason(.keptLocal, ratio: 2.0)])
        // This Mac at 2.25: 4x the room, so the clone is worth it, and the reason says it clones.
        let busy = [Self.mac(Self.here, "MacBook Pro", local: true, sample: FleetRoomTests.sample(agents: 3)), Self.mac(Self.mini, "Mac mini", repo: false)]
        let (sent, reasons) = try #require(Self.placed(FleetPlacement.place(host: nil, macs: busy)))
        #expect(sent == Self.mini && reasons == [FleetPlacementReason(.mostRoom, ratio: 4.0), FleetPlacementReason(.willClone)])
    }

    @Test func autoPrefersAMacThatHasTheRepoOverOneThatWouldCloneItAtTheSameRoom() throws {
        let macs = [Self.mac(Self.mini, "Mac mini", repo: false), Self.mac(Self.studio, "Mac Studio", repo: true)]
        let (id, reasons) = try #require(Self.placed(FleetPlacement.place(host: nil, macs: macs)))
        #expect(id == Self.studio && !reasons.contains(FleetPlacementReason(.willClone)))
        // Alone, a Mac without the repo is still a place to run it.
        #expect(Self.placed(FleetPlacement.place(host: nil, macs: [Self.mac(Self.mini, "Mac mini", repo: false)]))?.1
                == [FleetPlacementReason(.onlyChoice), FleetPlacementReason(.willClone)])
        // Only a fleet no Mac has said anything about has nowhere to look.
        #expect(FleetPlacement.place(host: nil, macs: [Self.mac(Self.mini, "Mac mini", repo: nil)]) == .refuse(code: FleetDispatchCode.repoMissing, detail: nil))
    }

    @Test func everyMacThatHasTheRepoLackingTheSameToolIsRefusedNotWaited() {
        let macs = [Self.mac(Self.here, "MacBook Pro", local: true, lacks: [.git]), Self.mac(Self.mini, "Mac mini", lacks: [.git])]
        #expect(FleetPlacement.place(host: nil, macs: macs) == .refuse(code: FleetDispatchCode.hostNotReady, detail: "git"))
    }

    @Test func aMacThatIsAsleepIsNotCountedAndNobodyHavingRoomWaits() {
        let macs = [Self.mac(Self.mini, "Mac mini", connected: false)]
        #expect(FleetPlacement.place(host: nil, macs: macs) == .waitForRoom)
        #expect(FleetPlacement.place(host: nil, macs: [Self.mac(Self.mini, "Mac mini", sample: Self.busy(0.99))]) == .waitForRoom)
    }

    // MARK: Named

    @Test func aNamedMacBypassesScoringButNotTheFacts() throws {
        let overloaded = Self.mac(Self.mini, "Mac mini", sample: Self.busy(0.99), weight: .manualOnly)
        let (id, reasons) = try #require(Self.placed(FleetPlacement.place(host: "mac MINI", macs: [overloaded, Self.mac(Self.studio, "Mac Studio")])))
        #expect(id == Self.mini && reasons == [FleetPlacementReason(.named)], "even a busy, Manual only Mac can be named")
        // A named Mac without the repo is never refused for it and never rerouted: it clones it first.
        #expect(FleetPlacement.place(host: "Mac mini", macs: [Self.mac(Self.mini, "Mac mini", repo: false), Self.mac(Self.studio, "Mac Studio")])
                == .place(hostID: Self.mini, reasons: [FleetPlacementReason(.named), FleetPlacementReason(.willClone)]))
        #expect(FleetPlacement.place(host: "Mac mini", macs: [Self.mac(Self.mini, "Mac mini", lacks: [.xcode])], needsXcode: true)
                == .refuse(code: FleetDispatchCode.hostNotReady, detail: "Xcode"))
        #expect(FleetPlacement.place(host: "Mac mini", macs: [Self.mac(Self.mini, "Mac mini", repo: nil)])
                == .refuse(code: FleetDispatchCode.hostNotReady, detail: "unknown"))
    }

    @Test func aNamedMacThatIsAsleepIsWaitedForAndAnUnknownNameIsRefused() {
        let asleep = Self.mac(Self.mini, "Mac mini", connected: false, repo: nil, sample: nil)
        #expect(FleetPlacement.place(host: "Mac mini", macs: [asleep]) == .waitForWake(hostID: Self.mini, reasons: [FleetPlacementReason(.named)]))
        #expect(FleetPlacement.place(host: "Mac Pro", macs: [asleep]) == .refuse(code: FleetDispatchCode.noSuchHost, detail: "Mac Pro"))
    }

    @Test func aMacCanBeNamedByIDAndThisMacCanBeNamed() throws {
        let macs = [Self.mac(Self.here, "MacBook Pro", local: true), Self.mac(Self.mini, "Mac mini")]
        #expect(try #require(Self.placed(FleetPlacement.place(host: Self.mini.uuidString.lowercased(), macs: macs))).0 == Self.mini)
        #expect(try #require(Self.placed(FleetPlacement.place(host: "MacBook Pro", macs: macs))).0 == Self.here)
    }

    @Test func autoIsNothingOrTheWord() {
        #expect(FleetPlacement.isAuto(nil) && FleetPlacement.isAuto("") && FleetPlacement.isAuto(" Auto ") && !FleetPlacement.isAuto("Mac mini"))
    }

    // MARK: What a Mac says it can start

    static func offering(_ models: [String]?, unverified: Set<String> = []) -> FleetPlacement.Mac {
        var mac = Self.mac(Self.mini, "Mac mini")
        mac.models = models
        mac.unverified = unverified
        return mac
    }

    /// The Mac that runs the thread resolves its model with no default harness: a bare model is any harness's that lists it, one led by
    /// a harness is only that harness's, and pi's own is led by "pi:".
    @Test func aModelIsMatchedAsTheMacThatRunsItWouldResolveIt() {
        let mac = Self.offering(["anthropic/claude-x", "kestrel:openai/gpt-y", "openrouter/vendor/model:free"])
        #expect(!mac.lacks(model: "anthropic/claude-x") && !mac.lacks(model: "pi:anthropic/claude-x"))
        #expect(mac.lacks(model: "kestrel:anthropic/claude-x"), "pi's row is not Kestrel's")
        #expect(!mac.lacks(model: "openai/gpt-y") && !mac.lacks(model: "kestrel:openai/gpt-y"))
        #expect(mac.lacks(model: "pi:openai/gpt-y"), "a moved pi thread is not given to another harness that lists its model")
        #expect(!mac.lacks(model: "openrouter/vendor/model:free"), "a model keeps its own colons")
        #expect(mac.lacks(model: "anthropic/claude-z") && mac.lacks(model: "codex:"))
        #expect(!mac.lacks(model: nil) && !Self.offering(nil).lacks(model: "anthropic/claude-z"), "an older Mac says nothing and refuses nothing")
    }

    @Test func aHarnessAMacCouldNotVerifyIsNeitherOfferedNorRefused() throws {
        let mac = Self.offering(["anthropic/claude-x"], unverified: ["codex"])
        #expect(!mac.lacks(model: "codex:openai/gpt-y"), "unknown is not missing: that Mac decides when the work arrives")
        #expect(!mac.lacks(model: "openai/gpt-y"), "a bare model could be the unverified harness's")
        #expect(mac.lacks(model: "kestrel:openai/gpt-y"), "a harness it did verify still refuses what it doesn't list")
        // Verified everywhere else, Auto still passes by the Mac that is known not to have it.
        var known = Self.mac(Self.studio, "Mac Studio")
        known.models = ["anthropic/claude-x"]
        let (id, _) = try #require(Self.placed(FleetPlacement.place(host: nil, macs: [known, mac], model: "codex:openai/gpt-y")))
        #expect(id == Self.mini)
    }

    @Test func aMacThatCheckedAndCanStartNothingTakesNoWorkNamedOrAuto() {
        let none = Self.offering([])
        #expect(none.startsNothing && !Self.offering([], unverified: ["pi"]).startsNothing && !Self.offering(nil).startsNothing)
        // A thread that names no model takes that Mac's default, and it has nothing to start one on.
        #expect(FleetPlacement.place(host: "Mac mini", macs: [none]) == .refuse(code: FleetDispatchCode.hostNotReady, detail: FleetPlacement.noModels))
        #expect(FleetPlacement.place(host: nil, macs: [none]) == .refuse(code: FleetDispatchCode.hostNotReady, detail: FleetPlacement.noModels))
        let here = Self.mac(Self.here, "MacBook Pro", local: true)
        #expect(Self.placed(FleetPlacement.place(host: nil, macs: [here, none]))?.0 == Self.here, "never the Mac that can't start it")
    }
}

/// A repository with no origin is named by its first commit, the same on every Mac that has a copy.
@Suite("Local repo keys")
struct LocalRepoKeyTests {
    @Test func aFirstCommitNamesTheRepoAndAnythingElseDoesNot() {
        let key = CanonicalRepoKey.local(rootCommit: "4E1C9A2F0B7D3A55B8C1E94D0A6F2B7733AA1C90\n")
        #expect(key == "local/4e1c9a2f0b7d" && key.map(CanonicalRepoKey.isLocal) == true)
        #expect(CanonicalRepoKey.local(rootCommit: "") == nil && CanonicalRepoKey.local(rootCommit: "not a commit") == nil && CanonicalRepoKey.local(rootCommit: "abc") == nil)
        #expect(!CanonicalRepoKey.isLocal("github.com/acme/web"))
        #expect(CanonicalRepoKey(remote: "/Users/dev/web") == nil, "a path is no origin another Mac can use")
    }
}
