import AppKit
import Foundation
import ImageIO
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdTestSupport
@testable import ShepherdSessions

/// The lead's composer on the owner: pictures, model, reasoning level and speed travel with a message,
/// are checked before anything is kept, are pinned to the message that carried them, and never touch the
/// engineers or leave raw bytes behind.
@Suite("Orchestrator composer", .integrationTimeLimit)
struct OrchestratorComposerTests {
    static let catalog = ModelListing(
        models: ["stub/model-a", "stub/model-b", "other/blind", "stub/plain"], defaultModel: "stub/model-a",
        withoutThinking: ["stub/plain"], thinkingLevels: ["stub/model-b": ["off", "low", "high"]],
        serviceTiers: ["stub/model-a": ["standard", "fast"]], withoutImages: ["other/blind"])

    /// A real PNG, with `marker` after its end (a decoder ignores trailing bytes), padded to `bytes`.
    static func png(bytes: Int = 0, marker: String = "") -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 40, pixelsHigh: 40, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                   isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        var data = rep.representation(using: .png, properties: [:])!
        data.append(Data(marker.utf8))
        if bytes > data.count { data.append(Data(repeating: 0x2E, count: bytes - data.count)) }
        return data
    }

    /// Real picture bytes of a type that is not PNG.
    static func tiff() -> Data {
        let context = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, "public.tiff" as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return data as Data
    }

    static func image(bytes: Int = 0, marker: String = "", name: String? = nil) -> NativeImage {
        NativeImage(mimeType: "image/png", data: png(bytes: bytes, marker: marker), name: name)
    }

    final class Fixture {
        let root: URL
        let owner: OrchestratorOwner
        let effects = Locked<[OrchestratorOwner.Effect]>([])
        let id = OrchestratorID()

        init(models: ModelListing = OrchestratorComposerTests.catalog) throws {
            root = try makeScratchDirectory("composer")
            let effects = effects
            owner = OrchestratorOwner(directory: root.appendingPathComponent("orchestrators")) { effect in
                effects.withValue { $0.append(effect) }
            }
            owner.setModels(models)
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        var launches: [OrchestratorOwner.Launch] {
            effects.withValue { $0.compactMap { if case let .launch(launch) = $0 { launch } else { nil } } }
        }
        var stops: [AgentID] {
            effects.withValue { $0.compactMap { if case let .stop(agent) = $0 { agent } else { nil } } }
        }
        func read() throws -> OrchestratorResult { try owner.request(.read(id)) }
        var lead: OrchestratorSummary? { try? read().leads.first }

        @discardableResult
        func compose(_ text: String = "", images: [NativeImage] = [], model: String? = nil, thinking: String? = nil,
                     tier: ServiceTier? = nil, operation: UUID = UUID()) throws -> OrchestratorResult {
            try owner.request(.compose(id, operationID: operation, expectedRevision: lead?.revision ?? 0, text: text, images: images,
                                       model: model, thinking: thinking, serviceTier: tier))
        }

        @discardableResult
        func message(_ text: String) throws -> OrchestratorResult {
            try owner.request(.message(id, operationID: UUID(), expectedRevision: lead?.revision ?? 0, text: text))
        }

        func finish(_ launch: OrchestratorOwner.Launch, _ text: String = "Done") {
            owner.finish(launch.turn.agent, result: .success(text))
        }

        /// Every byte the owner keeps for this team on disk.
        func storedBytes() throws -> [Data] {
            let base = root.appendingPathComponent("orchestrators")
            let files = FileManager.default.enumerator(at: base, includingPropertiesForKeys: [.isRegularFileKey])?.compactMap { $0 as? URL } ?? []
            return try files.filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }.map { try Data(contentsOf: $0) }
        }
    }

    @Test func aMessageCarriesItsPicturesAndChoiceToTheLeadAndLeavesOnlyACountBehind() throws {
        let f = try Fixture()
        let picture = Self.image(bytes: 4_000, marker: "ZEBRA-MARKER-7731", name: "private-name.png")
        let result = try f.compose("Look at this", images: [picture], model: "stub/model-b", thinking: "high")
        let launch = try #require(f.launches.last)
        #expect(launch.turn.model == "stub/model-b" && launch.turn.thinking == "high")
        #expect(launch.images == [picture] && launch.reassert && launch.prompt == "Look at this")
        #expect(result.leads.first?.model == "stub/model-b" && result.leads.first?.thinking == "high")
        #expect(result.entries.last?.kind == .person)
        #expect(result.entries.last?.text == "Look at this\n\n1 image attached")
        #expect(result.entries.last?.messageText == "Look at this")
        #expect(result.entries.last?.imageCount == 1)
        let stored = try f.storedBytes()
        #expect(!stored.isEmpty)
        let needles = [Data("ZEBRA-MARKER-7731".utf8), Data("private-name".utf8), Data(picture.data.base64EncodedString().prefix(80).utf8)]
        for data in stored { for needle in needles { #expect(data.range(of: needle) == nil) } }
    }

    @Test func anImageOnlySendIsAMessageNamedByItsPictures() throws {
        let f = try Fixture()
        let result = try f.compose(images: [Self.image(), Self.image()])
        let launch = try #require(f.launches.last)
        #expect(launch.prompt.isEmpty && launch.images.count == 2 && !launch.reassert)
        #expect(result.entries.last?.text == "2 images attached")
        #expect(result.entries.last?.messageText == "")
        #expect(result.entries.last?.imageCount == 2)
        #expect(result.leads.first?.name == "Image")
        #expect(result.leads.first?.model == nil, "no choice was made, so the host default stays in charge")
    }

    @Test func aRefusedSendChangesNothingAndStartsNothing() throws {
        let f = try Fixture()
        try f.message("Start")
        let before = try #require(f.lead?.revision), launches = f.launches.count
        let tiff = NativeImage(mimeType: "image/png", data: Self.tiff())
        let refused: [(String, () throws -> Void)] = [
            ("bytes that are no picture", { try f.compose("x", images: [NativeImage(mimeType: "image/png", data: Data("not a picture".utf8))]) }),
            ("a picture labelled as another type", { try f.compose("x", images: [tiff]) }),
            ("a type the thread does not offer", { try f.compose("x", images: [NativeImage(mimeType: "image/gif", data: Self.png())]) }),
            ("five pictures", { try f.compose("x", images: (0..<5).map { _ in Self.image() }) }),
            ("a picture over the limit", { try f.compose("x", images: [Self.image(bytes: NativeImage.maxBytes + 1)]) }),
            ("pictures for a model that cannot read them", { try f.compose("x", images: [Self.image()], model: "other/blind") }),
            ("a model this host does not have", { try f.compose("x", model: "nope/none") }),
            ("a level the model lacks", { try f.compose("x", model: "stub/model-b", thinking: "xhigh") }),
            ("a level that is not one", { try f.compose("x", thinking: "bogus") }),
            ("a level for a model without reasoning", { try f.compose("x", model: "stub/plain", thinking: "low") }),
            ("a speed the model does not offer", { try f.compose("x", model: "stub/model-b", tier: .fast) }),
            ("nothing at all", { try f.compose("", model: "stub/model-b") }),
        ]
        for (what, send) in refused {
            #expect(throws: OrchestrationError.self, "\(what)") { try send() }
        }
        #expect(f.lead?.revision == before && f.lead?.model == nil && f.launches.count == launches)
        // Still accepted: the same models at the levels they do take, and Off for one without reasoning.
        try f.compose("ok", model: "stub/plain", thinking: "off")
        #expect(f.lead?.model == "stub/plain" && f.lead?.thinking == "off")
    }

    @Test func aRetryOfTheSameOperationIsOneTurnAndADifferentPayloadIsRefused() throws {
        let f = try Fixture()
        try f.message("Start")
        let operation = UUID(), picture = Self.image(bytes: 2_000, marker: "a")
        let first = try f.compose("again", images: [picture], model: "stub/model-b", operation: operation)
        let retry = try f.owner.request(.compose(f.id, operationID: operation, expectedRevision: 1, text: "again", images: [picture],
                                                 model: "stub/model-b", thinking: nil, serviceTier: nil))
        #expect(retry.entries.filter { $0.kind == .person }.count == first.entries.filter { $0.kind == .person }.count)
        #expect(throws: OrchestrationError.self) {
            try f.compose("again", images: [Self.image(bytes: 2_000, marker: "b")], model: "stub/model-b", operation: operation)
        }
        #expect(throws: OrchestrationError.self) { try f.compose("again", images: [picture], model: "stub/model-a", operation: operation) }
        let launches = f.launches.count
        f.finish(try #require(f.launches.last))
        #expect(f.launches.count == launches + 1, "the one queued turn, not two")
        f.finish(try #require(f.launches.last))
        #expect(f.launches.count == launches + 1)
    }

    @Test func rejectedFirstDirectionsLeaveNoLeadOrFolderAndTheSameIDCanRetry() throws {
        let f = try Fixture()
        let folder = f.root.appendingPathComponent("orchestrators/\(f.id.rawValue)")
        let operation = UUID()
        #expect(throws: OrchestrationError.self) { try f.message("Stop the team") }
        #expect(throws: OrchestrationError.self) { try f.message("resume") }
        #expect(throws: OrchestrationError.self) { try f.compose("Stop everything", images: [Self.image()]) }
        #expect(throws: OrchestrationError.self) { try f.compose("Resume", model: "stub/model-b", operation: operation) }
        #expect(throws: OrchestrationError.self) { try f.compose("Start", model: "missing") }
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(try f.owner.request(.list).leads.isEmpty)
        #expect(f.launches.isEmpty && f.stops.isEmpty)
        try f.compose("Start", model: "stub/model-b", operation: operation)
        #expect(f.lead?.id == f.id && f.launches.count == 1)
        #expect(FileManager.default.fileExists(atPath: folder.path))
        try f.compose("Start", model: "stub/model-b", operation: operation)
        #expect(f.launches.count == 1)
    }

    @Test func aFirstSendNeverAdoptsOrRemovesAnExistingLeadFolder() throws {
        let f = try Fixture()
        let folder = f.root.appendingPathComponent("orchestrators/\(f.id.rawValue)")
        _ = try f.owner.request(.list)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let sentinel = folder.appendingPathComponent("keep.txt")
        let data = Data("keep this".utf8)
        try data.write(to: sentinel)
        do {
            try f.message("Start")
            Issue.record("Accepted an existing lead folder.")
        } catch let error as OrchestrationError {
            #expect(error.description.contains("Start a new lead"))
            #expect(!error.description.contains(folder.path))
        }
        #expect(try Data(contentsOf: sentinel) == data)
        #expect(try f.owner.request(.list).leads.isEmpty)
        #expect(f.launches.isEmpty)
    }

    @Test func ordinaryStopAndResumeProseQueuesWithOrWithoutSettingsAndImages() throws {
        let f = try Fixture()
        let text = "Stop using tabs in the config"
        let image = Self.image()
        try f.message(text)
        try f.compose(text, images: [image], model: "stub/model-b")
        try f.message("Resume writing the docs")
        #expect(f.lead?.stopped == false && f.launches.count == 1 && f.stops.isEmpty)
        let first = try #require(f.launches.first)
        #expect(first.prompt == text)
        f.finish(first)
        let second = try #require(f.launches.last)
        #expect(second.prompt == text && second.images == [image] && second.turn.model == "stub/model-b")
        f.finish(second)
        #expect(f.launches.last?.prompt == "Resume writing the docs")
        try f.message(" STOP everything ")
        #expect(f.lead?.stopped == true && f.stops.count == 1)
        f.finish(try #require(f.launches.last))
        try f.message("Resume the team")
        #expect(f.lead?.stopped == false && f.launches.count == 3)
    }

    @Test func aTextOnlyComposeIsTheMessageItsRetriesAndItsStopWords() throws {
        let f = try Fixture()
        let operation = UUID()
        _ = try f.owner.request(.message(f.id, operationID: operation, expectedRevision: 0, text: "Plan the work"))
        _ = try f.owner.request(.compose(f.id, operationID: operation, expectedRevision: 0, text: "Plan the work", images: [],
                                         model: nil, thinking: nil, serviceTier: nil))
        #expect(f.launches.count == 1)
        try f.compose("stop")
        #expect(f.lead?.stopped == true)
    }

    @Test func aStopOrResumeNeverCarriesAttachmentsOrSettingsAway() throws {
        let f = try Fixture()
        try f.message("Start")
        let launches = f.launches.count, revision = try #require(f.lead?.revision)
        #expect(throws: OrchestrationError.self) { try f.compose("stop", images: [Self.image()]) }
        #expect(throws: OrchestrationError.self) { try f.compose("Stop", model: "stub/model-b") }
        #expect(throws: OrchestrationError.self) { try f.compose("stop", tier: .fast) }
        #expect(f.lead?.stopped == false && f.lead?.revision == revision && f.stops.isEmpty && f.launches.count == launches)
        // Other words that begin with one are an ordinary message with its picture.
        try f.compose("stop using tabs; see picture", images: [Self.image()])
        #expect(f.lead?.stopped == false)
        // A real Stop still wins over a stale draft and stops only the lead's own turn.
        _ = try f.owner.request(.stop(f.id, operationID: UUID(), expectedRevision: 0, initiativeID: nil))
        #expect(f.lead?.stopped == true && f.stops.count == 1)
    }

    @Test func aTextMessageInheritsTheLeadsChoiceAndQueuedTurnsKeepTheirOwn() throws {
        let f = try Fixture()
        try f.compose("one", model: "stub/model-b", thinking: "high")
        try f.message("two")                        // text only: inherits model-b / high
        try f.compose("three", images: [Self.image()])  // nothing explicit: inherits too
        try f.compose("four", model: "stub/model-a", thinking: "low")
        let first = try #require(f.launches.first)
        #expect(first.turn.model == "stub/model-b" && first.turn.thinking == "high")
        var models: [String?] = [], levels: [String?] = [], pictures: [Bool] = []
        for _ in 0..<3 {
            f.finish(try #require(f.launches.last))
            let next = try #require(f.launches.last)
            models.append(next.turn.model); levels.append(next.turn.thinking); pictures.append(next.images.count == 1)
        }
        #expect(models == ["stub/model-b", "stub/model-b", "stub/model-a"])
        #expect(levels == ["high", "high", "low"])
        #expect(pictures == [false, true, false])
        #expect(f.lead?.model == "stub/model-a" && f.lead?.thinking == "low")
    }

    @Test func switchingModelsMovesAnInheritedLevelAndResetsASpeedTheNewModelLacks() throws {
        let f = try Fixture()
        try f.compose("one", model: "stub/model-a", thinking: "minimal", tier: .fast)
        #expect(f.lead?.serviceTier == .fast)
        try f.compose("two", model: "stub/model-b")
        #expect(f.lead?.thinking == "low", "Minimal is not offered; the nearest level above it is")
        #expect(f.lead?.serviceTier == .standard)
        try f.compose("three", model: "stub/plain")
        #expect(f.lead?.thinking == nil, "a model without reasoning has no level to inherit")
        #expect(throws: OrchestrationError.self) { try f.compose("four", tier: .fast) }
        try f.compose("five", model: "stub/model-a", tier: .fast)
        #expect(f.launches.first?.turn.serviceTier == .fast, "pinned to the message that chose it")
        #expect(f.lead?.serviceTier == .fast)
    }

    @Test func aReviewTurnAndNoEngineerFollowsTheLeadsChoice() throws {
        let f = try Fixture()
        let space = Space(name: "Atlas", path: f.root.appendingPathComponent("Atlas").path)
        try FileManager.default.createDirectory(atPath: space.path, withIntermediateDirectories: false)
        try f.compose("Investigate", model: "stub/model-b", thinking: "high")
        let lead = try #require(f.launches.last)
        _ = try f.owner.tool(.assign(operationID: UUID(), engineer: "Rowan", expertise: "Replay", initiative: nil, spaceID: space.id,
                                     title: "Fix alerts", prompt: "Check replay", model: nil), agent: lead.turn.agent, spaces: [space])
        let worker = try #require(f.launches.last { $0.space != nil })
        #expect(worker.turn.model == "stub/model-a" && worker.turn.thinking == nil && worker.turn.serviceTier == nil)
        #expect(worker.images.isEmpty && worker.reassert && worker.turn.model != lead.turn.model,
                "The worker must confirm its own selected model, not inherit the lead's choice")
        f.finish(lead)
        f.owner.finish(worker.turn.agent, result: .success("Reported"))
        let review = try #require(f.launches.last)
        #expect(review.space == nil && review.turn.reviewEvent)
        #expect(review.turn.model == "stub/model-b" && review.turn.thinking == "high" && review.reassert)
        #expect(review.images.isEmpty)
    }

    @Test func aMessageWhoseModelHasGoneWaitsAndHoldsTheOnesBehindIt() throws {
        let f = try Fixture()
        try f.message("Start")
        try f.compose("pick b", model: "stub/model-b")
        try f.message("after")
        dropModel(f, "stub/model-b")
        let launches = f.launches.count
        f.finish(try #require(f.launches.last))
        #expect(f.launches.count == launches, "it must not run on another model")
        f.owner.setModels(Self.catalog)
        #expect(f.launches.count == launches + 1 && f.launches.last?.turn.model == "stub/model-b")
        f.finish(try #require(f.launches.last))
        #expect(f.launches.last?.prompt == "after")
    }

    private func dropModel(_ f: Fixture, _ model: String) {
        var listing = Self.catalog
        listing.models.removeAll { $0 == model }
        f.owner.setModels(listing)
    }

    @Test func aStopClearsWaitingPicturesAndAnEndedTurnReleasesItsOwn() throws {
        let f = try Fixture()
        try f.message("Start")
        let big = (0..<4).map { Self.image(bytes: 1_200_000, marker: "m\($0)") }
        try f.compose("a", images: big)
        try f.compose("b", images: big)
        #expect(throws: OrchestrationError.self, "a third would hold more than the team may") { try f.compose("c", images: big) }
        f.finish(try #require(f.launches.last))      // a launches; its pictures stay until it ends
        #expect(throws: OrchestrationError.self) { try f.compose("c", images: big) }
        f.finish(try #require(f.launches.last))      // a ends, b launches
        try f.compose("c", images: big)
        _ = try f.owner.request(.stop(f.id, operationID: UUID(), expectedRevision: 0, initiativeID: nil))
        f.finish(try #require(f.launches.last))
        #expect(throws: OrchestrationError.self, "Only Stop can use a stale revision") {
            try f.owner.request(.resume(f.id, operationID: UUID(), expectedRevision: 0, initiativeID: nil))
        }
        let revision = try #require(f.lead?.revision)
        _ = try f.owner.request(.resume(f.id, operationID: UUID(), expectedRevision: revision, initiativeID: nil))
        try f.compose("d", images: big)
        #expect(f.launches.last?.prompt == "d" && f.launches.last?.images.count == 4)
    }

    @Test func theLeadChoiceSurvivesARestartAndBusyShowsOnlyWhileTheLeadHasWork() throws {
        let f = try Fixture()
        try f.compose("Start", model: "stub/model-b", thinking: "low")
        #expect(f.lead?.leadBusy == true)
        #expect(try f.owner.request(.list).leads.first?.leadBusy == true)
        f.finish(try #require(f.launches.last))
        #expect(f.lead?.leadBusy == false)
        try f.message("More")
        #expect(f.lead?.leadBusy == true)
        let reopened = OrchestratorOwner(directory: f.root.appendingPathComponent("orchestrators")) { _ in }
        let restored = try #require(reopened.request(.read(f.id)).leads.first)
        #expect(restored.model == "stub/model-b" && restored.thinking == "low" && restored.leadBusy == false)
        #expect(try reopened.request(.list).leads.first?.leadBusy == false)
    }
}
