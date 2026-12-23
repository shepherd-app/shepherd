import Foundation
import Testing
import ShepherdProtocol
@testable import ShepherdSessions

/// What the materializer does between a Mac's real state and the store: seeds, local edits as ops,
/// store winners written back, and never echoing its own writes.
@Suite("Fleet materializer")
struct FleetMaterializerTests {
    /// A Mac's state in memory: file-like units (blobs) and setting-like ones (inline).
    final class Source: FleetUnitSource, @unchecked Sendable {
        var values: [String: Data]
        let units: [String]
        let blobUnits: Set<String>
        var seedable: (String, Data) -> Bool = { _, value in !value.isEmpty }
        var failing: Error?
        var written: [(unit: String, value: String?, origin: String)] = []
        var asynchronous = false
        var ready = true
        /// Units it can't vouch for.
        var withheld: Set<String> = []
        /// How often a pass asked whether it can read at all.
        var readinessChecks = 0
        /// How often a pass asked it to write, whether it did or not.
        var writeAttempts = 0

        init(units: [String], blobUnits: Set<String> = [], values: [String: String] = [:]) {
            self.units = units
            self.blobUnits = blobUnits
            self.values = values.mapValues { Data($0.utf8) }
        }

        var isReady: Bool { readinessChecks += 1; return ready }
        var writesAsynchronously: Bool { asynchronous }
        func storesBlob(_ unit: String) -> Bool { blobUnits.contains(unit) }
        func withholds(_ unit: String) -> Bool { withheld.contains(unit) }
        func read() -> [String: Data] { values }
        func isSeedable(_ unit: String, _ value: Data) -> Bool { seedable(unit, value) }
        func write(_ unit: String, _ value: Data?, origin: String) throws {
            writeAttempts += 1
            if let failing { throw failing }
            written.append((unit, value.map { String(decoding: $0, as: UTF8.self) }, origin))
            if !asynchronous { values[unit] = value }
        }
    }

    static let file = "instruction:AGENTS.md"
    static let setting = "setting:host.defaultModel"
    static let macA = UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!
    static let macB = UUID(uuidString: "00000000-0000-0000-0000-00000000000B")!

    final class Clock: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1_000)
    }

    struct Mac {
        let store: FleetStore
        let materializer: FleetMaterializer
        let source: Source
        let clock: Clock

        init(_ id: UUID, dir: URL, values: [String: String] = [:]) throws {
            let clock = Clock()
            let folder = dir.appendingPathComponent(id.uuidString.suffix(1) + "-store")
            store = try FleetStore(directory: folder, mac: id, clock: { clock.now })
            materializer = FleetMaterializer(store: store, directory: folder, clock: { clock.now })
            source = Source(units: [FleetMaterializerTests.file, FleetMaterializerTests.setting], blobUnits: [FleetMaterializerTests.file], values: values)
            materializer.add(source)
            self.clock = clock
        }

        func text(_ unit: String) -> String? { source.values[unit].map { String(decoding: $0, as: UTF8.self) } }
        @discardableResult func scan() -> [FleetOp] { materializer.scan(name: "Mac \(store.mac.uuidString.suffix(1))") }
        func apply() -> (notices: [FleetMaterializer.Notice], failed: Bool) { materializer.materialize(name: "Mac \(store.mac.uuidString.suffix(1))") }

        /// Everything `other` lacks, as a peer would send it.
        func send(to other: Mac) {
            for op in store.ops(after: other.store.vector) {
                _ = other.store.receive(op)
                if let hash = op.blobHash, let data = store.blob(hash) { _ = other.store.putBlob(data, named: hash) }
            }
        }
    }

    /// Macs A and B in a scratch folder that is removed after `body`.
    private func withPair(a: [String: String], b: [String: String], _ body: (Mac, Mac) throws -> Void) throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try body(try Mac(Self.macA, dir: dir, values: a), try Mac(Self.macB, dir: dir, values: b))
    }

    /// A's newer setting reaches B, whose app applies a write later.
    private func deliverNewerToAsyncB(_ a: Mac, _ b: Mac) {
        a.scan()
        b.source.asynchronous = true
        b.clock.now = b.clock.now.addingTimeInterval(100)
        b.scan()
        a.clock.now = a.clock.now.addingTimeInterval(500)
        a.source.values[Self.setting] = Data("\"newer\"".utf8)
        a.scan()
        a.send(to: b)
        _ = b.apply()
    }

    // MARK: Seeds

    @Test func theFirstScanSeedsOnlyWhatIsWorthSharing() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let mac = try Mac(Self.macA, dir: dir, values: [Self.file: "# How I work", Self.setting: "null"])
        mac.source.seedable = { unit, value in unit == Self.file && !value.isEmpty }
        let ops = mac.scan()
        #expect(ops.map(\.unit) == [Self.file] && ops.first?.seed == true, "a default value doesn't outvote another Mac's choice")
        #expect(mac.store.blob(try #require(ops.first?.blobHash)) == Data("# How I work".utf8))
        #expect(mac.scan().isEmpty, "looking again changes nothing")
    }

    @Test func theFirstMacToSyncIsTheReferenceAndTheOthersCopyIsSetAsideNotLost() throws {
        try withPair(a: [Self.file: "reference text"], b: [Self.file: "joiner's own text"]) { reference, joiner in
            reference.scan()
            reference.clock.now = reference.clock.now.addingTimeInterval(60)
            joiner.clock.now = joiner.clock.now.addingTimeInterval(120)
            joiner.scan()

            reference.send(to: joiner)
            let result = joiner.apply()
            #expect(joiner.text(Self.file) == "reference text")
            #expect(result.notices == [FleetMaterializer.Notice(unit: Self.file, from: "Mac A")], "the sync line says what it replaced")
            #expect(joiner.source.written.first?.origin == "Mac A", "the save is attributed to the Mac the text came from")
            let kept = joiner.store.history(of: Self.file)
            #expect(kept.count == 1 && kept[0].macName == "Mac B", "the joiner's own copy is in history")
            if case .blob(let hash, _) = kept[0].change { #expect(joiner.store.blob(hash) == Data("joiner's own text".utf8)) } else { Issue.record("not a blob") }

            joiner.send(to: reference)
            #expect(reference.apply().notices.isEmpty && reference.text(Self.file) == "reference text", "the reference keeps its text")
        }
    }

    @Test func theReplacedCopyIsStillNamedWhenCompactionDroppedTheSeedBeforeTheContentArrived() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let reference = try Mac(Self.macA, dir: dir, values: [Self.file: "reference text"])
        let joiner = try Mac(Self.macB, dir: dir, values: [Self.file: "joiner's own text"])
        reference.scan()
        joiner.clock.now = joiner.clock.now.addingTimeInterval(60)
        joiner.scan()

        // The winning op arrives ahead of its blob, and the fold runs in between.
        let winner = try #require(reference.store.winner(of: Self.file))
        _ = joiner.store.receive(winner)
        #expect(joiner.apply().notices.isEmpty && joiner.text(Self.file) == "joiner's own text")
        joiner.store.setKnownPeers([Self.macA])
        joiner.store.noteAck(Self.macA, joiner.store.vector)
        joiner.store.compact(now: joiner.clock.now)
        #expect(joiner.store.lastOwnOp(of: Self.file) == nil, "the seed op is folded away")

        let hash = try #require(winner.blobHash)
        #expect(joiner.store.putBlob(try #require(reference.store.blob(hash)), named: hash))
        #expect(joiner.apply().notices == [FleetMaterializer.Notice(unit: Self.file, from: "Mac A")])
        #expect(joiner.text(Self.file) == "reference text")
    }

    @Test func aHistoryEntryWrittenBeforeSeedWasKeptStillDecodes() throws {
        let entry = FleetHistoryEntry(unit: Self.file, mac: Self.macA, macName: "Mac A", seq: 1, hlc: FleetHLC(wallMs: 1),
                                      change: .value("old"), recordedAt: 1, reason: "superseded")
        let data = try JSONEncoder().encode(entry)
        #expect(!String(decoding: data, as: UTF8.self).contains("seed"))
        #expect(try JSONDecoder().decode(FleetHistoryEntry.self, from: data) == entry)
    }

    @Test func aMacWithNothingToShareJustTakesTheFleetsCopyAndSaysNothing() throws {
        try withPair(a: [Self.file: "text"], b: [Self.file: ""]) { reference, blank in
            reference.scan()
            blank.scan()
            reference.send(to: blank)
            #expect(blank.apply().notices.isEmpty && blank.text(Self.file) == "text")
        }
    }

    // MARK: Edits

    @Test func aPersonsEditBecomesAnOpAndBeatsAnyOlderSeed() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let mac = try Mac(Self.macA, dir: dir, values: [Self.file: "one"])
        mac.scan()
        mac.clock.now = mac.clock.now.addingTimeInterval(5)
        mac.source.values[Self.file] = Data("two".utf8)
        let edit = try #require(mac.scan().first)
        #expect(edit.unit == Self.file && !edit.seed)
        #expect(mac.store.winner(of: Self.file) == edit)
        // The setting, unset to set: a removed value is a deletion.
        mac.source.values[Self.setting] = Data("\"a\"".utf8)
        mac.scan()
        mac.source.values[Self.setting] = nil
        #expect(mac.scan().first?.change == .deletion)
    }

    @Test func aWriteTheMaterializerMadeNeverComesBackAsAnOp() throws {
        try withPair(a: [Self.file: "one"], b: [Self.file: "one"]) { a, b in
            a.scan()
            b.scan()
            a.clock.now = a.clock.now.addingTimeInterval(10)
            a.source.values[Self.file] = Data("two".utf8)
            a.scan()
            a.send(to: b)
            #expect(b.apply().notices.isEmpty && b.text(Self.file) == "two")
            let before = b.store.vector
            #expect(b.scan().isEmpty, "B's own write is not B's edit")
            #expect(b.store.vector == before)
        }
    }

    @Test func aValueWhoseBlobHasntArrivedIsLeftAloneUntilItDoes() throws {
        try withPair(a: [Self.file: "one"], b: [Self.file: ""]) { a, b in
            a.scan()
            b.scan()
            a.clock.now = a.clock.now.addingTimeInterval(10)
            a.source.values[Self.file] = Data("two".utf8)
            let op = try #require(a.scan().first)
            _ = b.store.receive(a.store.ops(after: b.store.vector).first { $0.seq == 1 }!)
            _ = b.store.receive(op)
            #expect(b.apply().failed == false && b.text(Self.file) == "", "no blob, no write: never a partial file")
            #expect(b.scan().isEmpty, "and the wait is not an edit")
            let hash = try #require(op.blobHash)
            _ = b.store.putBlob(try #require(a.store.blob(hash)), named: hash)
            _ = b.apply()
            #expect(b.text(Self.file) == "two")
        }
    }

    /// Something too big to sync is left out of what its source holds: that is not a deletion, and it isn't written over.
    @Test func aWithheldUnitIsNeitherPublishedAsDeletedNorWritten() throws {
        try withPair(a: [Self.file: "one"], b: [Self.file: "one"]) { a, b in
            a.scan()
            b.scan()
            a.source.withheld = [Self.file]
            a.source.values[Self.file] = nil
            #expect(a.scan().isEmpty, "absent and withheld says nothing")

            b.clock.now = b.clock.now.addingTimeInterval(10)
            b.source.values[Self.file] = Data("two".utf8)
            b.scan()
            b.send(to: a)
            _ = a.apply()
            #expect(a.source.written.isEmpty && a.text(Self.file) == nil, "and what another Mac wrote waits")

            // Back within the limit, a real deletion is still found.
            a.source.withheld = []
            a.source.values[Self.file] = Data("one".utf8)
            #expect(a.scan().isEmpty, "what was last seen there was kept")
            a.source.values[Self.file] = nil
            #expect(a.scan().map(\.change) == [.deletion])
        }
    }

    // MARK: Failures and refusals

    @Test func aWriteThatFailsIsTriedAgainAndNeverTurnsIntoAnOp() throws {
        try withPair(a: [Self.setting: "\"a\""], b: [Self.setting: "\"b\""]) { a, b in
            a.scan()
            b.clock.now = b.clock.now.addingTimeInterval(100)
            b.scan()
            a.send(to: b)
            b.source.failing = CocoaError(.fileWriteNoPermission)
            let first = b.apply()
            #expect(first.failed)
            let before = b.store.vector
            b.scan()
            #expect(b.store.vector[Self.macB] <= before[Self.macB], "pi holding its lock is not a local edit")
            b.source.failing = nil
            #expect(!b.apply().failed)
        }
    }

    @Test func aUnitThatIsWaitingForFilesIsNotTriedAgainUntilWhatItWaitsOnChanges() throws {
        try withPair(a: [Self.setting: "\"a\""], b: [Self.setting: "\"b\""]) { a, b in
            a.scan()
            b.clock.now = b.clock.now.addingTimeInterval(100)
            b.scan()
            a.send(to: b)
            // An extension whose files never match its meta: every pass asked it to write, read the files again and logged.
            b.source.failing = FleetUnitWaiting(description: "its files aren't all here yet")
            #expect(!b.apply().failed, "waiting is not a failure to retry on a timer")
            let attempts = b.source.writeAttempts
            #expect(attempts > 0)
            for _ in 0..<50 { _ = b.apply() }
            #expect(b.source.writeAttempts == attempts, "fifty more passes with nothing changed ask nothing more of it")

            // A file arriving is a change: it is tried again, and lands once it can.
            b.source.failing = nil
            b.source.values["setting:other"] = Data("x".utf8)
            let unchanged = b.apply()
            #expect(!unchanged.failed)
            #expect(b.source.writeAttempts > attempts, "what the source holds changed, so the write is asked for again")
            #expect(b.text(Self.setting) == "\"a\"" || b.text(Self.setting) == "\"b\"")
        }
    }

    @Test func aValueThisBuildDoesntUnderstandIsRefusedOnceAndNeverRevertedFleetWide() throws {
        try withPair(a: [Self.setting: "\"future\""], b: [Self.setting: "\"mine\""]) { a, b in
            a.scan()
            b.clock.now = b.clock.now.addingTimeInterval(100)
            b.scan()
            a.send(to: b)
            b.source.failing = FleetUnitRefused(description: "unknown value")
            let result = b.apply()
            #expect(!result.failed, "a refusal isn't retried")
            let before = b.store.vector[Self.macB]
            b.clock.now = b.clock.now.addingTimeInterval(60)
            #expect(b.scan().filter { !$0.seed }.isEmpty, "B's own value stays, and does not outvote the fleet's")
            #expect(b.store.vector[Self.macB] >= before)
        }
    }

    @Test func aSourceTheAppHasntReportedYetIsNotReadAsEmpty() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let mac = try Mac(Self.macA, dir: dir, values: [Self.setting: "\"a\""])
        mac.source.ready = false
        #expect(mac.scan().isEmpty && mac.apply().notices.isEmpty)
        mac.source.ready = true
        #expect(mac.scan().map(\.unit) == [Self.setting])
    }

    /// The fence before pi starts reads sign-ins only: a source that isn't one is not even asked whether it can read
    /// (for the skills it is a read of `skills.json`).
    @Test func aCredentialScanDoesNotAskASourceThatIsNotACredential() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let mac = try Mac(Self.macA, dir: dir, values: [Self.setting: "\"a\""])
        #expect(mac.materializer.scan(name: "Mac A", credentialsOnly: true).isEmpty)
        #expect(mac.source.readinessChecks == 0)
        #expect(mac.scan().map(\.unit) == [Self.setting])
        #expect(mac.source.readinessChecks == 1)
    }

    @Test func anAsynchronousWriteIsWaitedForNotTakenForAnEdit() throws {
        try withPair(a: [Self.setting: "\"a\""], b: [Self.setting: "\"b\""]) { a, b in
            deliverNewerToAsyncB(a, b)
            #expect(b.source.written.map(\.value) == ["\"newer\""])
            let before = b.store.vector[Self.macB]
            #expect(b.scan().isEmpty, "the app hasn't applied it yet: the old value is not a new edit")
            #expect(b.store.vector[Self.macB] == before)
            b.source.values[Self.setting] = Data("\"newer\"".utf8)
            #expect(b.scan().isEmpty)
            b.source.values[Self.setting] = Data("\"edited again\"".utf8)
            #expect(b.scan().count == 1, "and once it landed, edits count again")
        }
    }

    @Test func aPersonsEditWhileAnAsynchronousWriteIsInFlightIsStillTheirEdit() async throws {
        try withPair(a: [Self.setting: "\"a\""], b: [Self.setting: "\"b\""]) { a, b in
            deliverNewerToAsyncB(a, b)
            // Before the app applied "newer", the person picked a third value.
            b.clock.now = b.clock.now.addingTimeInterval(1)
            b.source.values[Self.setting] = Data("\"mine\"".utf8)
            let edit = try #require(b.scan().first)
            #expect(edit.change == .value("\"mine\"") && !edit.seed, "it is not mistaken for the write in flight")
        }
    }

    @Test func anAsynchronousWriteThatNeverLandsIsGivenUpOnNotRevertedFleetWide() throws {
        try withPair(a: [Self.setting: "\"a\""], b: [Self.setting: "\"b\""]) { a, b in
            deliverNewerToAsyncB(a, b)
            b.clock.now = b.clock.now.addingTimeInterval(FleetMaterializer.pendingPatience + 1)
            let before = b.store.vector
            #expect(b.scan().isEmpty && b.store.vector == before, "the app never applied it: the old value is not an edit")
        }
    }
}
