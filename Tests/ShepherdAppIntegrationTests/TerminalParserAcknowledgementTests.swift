import Foundation
import Testing
@testable import GhosttyTerminal
@testable import TerminalSurfaceKit
import ShepherdTestSupport

@Suite("Terminal parser acknowledgements", .integrationTimeLimit)
struct TerminalParserAcknowledgementTests {
    @Test @MainActor func aMissingInitialSurfaceHoldsOutputUntilRetirement() {
        let completed = Locked(0)
        var model: TerminalSurfaceModel? = TerminalSurfaceModel()
        model?.feed(Data([1, 2, 3])) { completed.withValue { $0 += 1 } }
        #expect(completed.current == 0, "pre-surface buffering must participate in backpressure")
        model = nil
        #expect(completed.current == 1, "teardown retires the pending completion exactly once")
    }

    @Test @MainActor func aReplayManagedAbsentSurfaceRetiresOutputWithoutHoldingOtherSessions() {
        let completed = Locked(0)
        var model: TerminalSurfaceModel? = TerminalSurfaceModel()
        model?.onSurfaceAttachmentChanged = { _ in }
        model?.feed(Data([1, 2, 3])) { completed.withValue { $0 += 1 } }
        #expect(completed.current == 1, "authoritative reattach replay replaces absent-surface bytes")
        model = nil
        #expect(completed.current == 1)
    }

    @Test func completionWaitsForTheActualWriterAndRetiresInvalidatedWrites() async throws {
        let entered = Locked(false)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let completed = Locked<[Int]>([])
        let written = Locked<[Data]>([])
        let access = InMemoryTerminalSurfaceAccess(write: { _, bytes in
            entered.withValue { $0 = true }
            release.wait()
            written.withValue { $0.append(bytes) }
        }, processExit: { _, _, _ in })
        access.setSurface(UnsafeMutableRawPointer(bitPattern: 1))
        access.enqueueWrite(Data([1])) { completed.withValue { $0.append(1) } }
        try await eventually("the actual parser writer to stall") { entered.current }
        access.enqueueWrite(Data([2])) { completed.withValue { $0.append(2) } }
        #expect(completed.current.isEmpty)
        // Invalidating generation must not strand the second completion, even though its
        // obsolete bytes must not be applied to a replacement surface.
        let clearing = Task.detached { access.setSurface(nil) }
        try await eventually("surface generation invalidation") { access.currentSurface == nil }
        release.signal()
        await clearing.value
        access.waitForPendingOutput()
        #expect(completed.current == [1, 2])
        #expect(written.current == [Data([1])])
        access.enqueueWrite(Data([3])) { completed.withValue { $0.append(3) } }
        #expect(completed.current == [1, 2, 3], "surfaceless retirement acknowledges exactly once")
    }
    @Test func aLargeWriteReachesTheParserInOrderInBoundedSlices() async throws {
        let written = Locked<[Data]>([])
        let completed = Locked(0)
        let access = InMemoryTerminalSurfaceAccess(write: { _, bytes in
            written.withValue { $0.append(bytes) }
        }, processExit: { _, _, _ in })
        access.setSurface(UnsafeMutableRawPointer(bitPattern: 1))
        let slice = InMemoryTerminalSurfaceAccess.writeSliceBytes
        let burst = Data((0..<(slice * 5 + 123)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        access.enqueueWrite(burst) { completed.withValue { $0 += 1 } }
        access.waitForPendingOutput()
        #expect(written.current.allSatisfy { $0.count <= slice }, "no parser call takes more than a slice")
        #expect(written.current.count == 6)
        #expect(written.current.reduce(Data(), +) == burst, "slicing neither drops nor reorders a byte")
        #expect(completed.current == 1, "one completion, after the last slice")
    }

    @Test func clearingASurfaceWaitsForOneSliceNotTheWholeBurst() async throws {
        let entered = Locked(false)
        let release = DispatchSemaphore(value: 0)
        let written = Locked<[Int]>([])
        let completed = Locked(0)
        let access = InMemoryTerminalSurfaceAccess(write: { _, bytes in
            let first = written.withValue { sizes -> Bool in sizes.append(bytes.count); return sizes.count == 1 }
            if first {
                entered.withValue { $0 = true }
                release.wait()
            }
        }, processExit: { _, _, _ in })
        let surface = UnsafeMutableRawPointer(bitPattern: 1)
        access.setSurface(surface)
        let slice = InMemoryTerminalSurfaceAccess.writeSliceBytes
        access.enqueueWrite(Data(count: slice * 64)) { completed.withValue { $0 += 1 } }
        try await eventually("the parser to take the first slice") { entered.current }
        // Teardown, as the main thread runs it, blocks while the parser holds the surface...
        let cleared = Locked(false)
        let clearing = Task.detached { cleared.withValue { $0 = access.clearSurface(ifMatches: surface) } }
        try await eventually("the surface to be retired") { access.currentSurface == nil }
        #expect(!cleared.current, "the surface is not released while the parser still uses it")
        // ...and only for that slice: the other 63 are retired unapplied.
        release.signal()
        await clearing.value
        #expect(cleared.current)
        access.waitForPendingOutput()
        #expect(written.current == [slice], "the rest of the burst is not fed to a surface that is gone")
        #expect(completed.current == 1, "the burst is still acknowledged exactly once")
    }
}
