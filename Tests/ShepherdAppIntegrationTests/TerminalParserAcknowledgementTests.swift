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

    /// The parser's thread waits for the main thread (a full app mailbox only a main-thread tick
    /// drains) while main tears the surface down: main must neither wait for the writer nor free
    /// what the writer still uses.
    @Test @MainActor func teardownNeverWaitsForAWriterThatIsWaitingForTheMainThread() async throws {
        let entered = DispatchSemaphore(value: 0)
        let mainTurn = DispatchSemaphore(value: 0)
        let written = Locked<[Int]>([])
        let freed = Locked(false)
        let freedWhenWriterResumed = Locked<Bool?>(nil)
        let mainServedWriter = Locked(false)
        let completed = Locked(0)
        let slice = InMemoryTerminalSurfaceAccess.writeSliceBytes
        let access = InMemoryTerminalSurfaceAccess(write: { _, bytes in
            let first = written.withValue { sizes -> Bool in sizes.append(bytes.count); return sizes.count == 1 }
            guard first else { return }
            entered.signal()
            // Needs one turn of the main queue, as a mailbox drain does.
            DispatchQueue.main.async { mainTurn.signal() }
            mainServedWriter.withValue { $0 = mainTurn.wait(timeout: .now() + 10) == .success }
            freedWhenWriterResumed.withValue { $0 = freed.current }
        }, processExit: { _, _, _ in })
        let surface = UnsafeMutableRawPointer(bitPattern: 1)!
        access.setSurface(surface)
        access.enqueueWrite(Data(count: slice * 64)) { completed.withValue { $0 += 1 } }
        // Main parks until the writer is inside the surface (its one blocking wait, bounded).
        #expect(entered.wait(timeout: .now() + 10) == .success)

        // The teardown, in the order the coordinator runs it, on the main thread, with the writer
        // inside the surface and waiting for main.
        #expect(access.clearSurface(ifMatches: surface), "clearing returns without waiting for the writer")
        let released = access.retire(surface) { freed.withValue { $0 = true } }
        #expect(!released, "the surface is not freed while the writer still uses it")
        #expect(!freed.current)

        // Main goes on running: its next turn is what the writer waits for, then the writer returns
        // and only after that is the surface freed, on the main thread.
        try await eventually("the surface to be freed after the writer returns") { freed.current }
        #expect(mainServedWriter.current, "the writer got the main-thread turn it waited for")
        #expect(freedWhenWriterResumed.current == false, "the surface stayed valid for the writer's whole call")
        access.waitForPendingOutput()
        #expect(written.current == [slice], "the rest of the burst is not fed to a surface that is gone")
        #expect(completed.current == 1, "the burst is still acknowledged exactly once")
    }

    @Test @MainActor func aSurfaceNoOneUsesIsFreedAtOnceAndAReplacedOneOnlyAfterItsWriterReturns() async throws {
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let access = InMemoryTerminalSurfaceAccess(write: { _, _ in
            entered.signal()
            _ = release.wait(timeout: .now() + 10)
        }, processExit: { _, _, _ in })
        let first = UnsafeMutableRawPointer(bitPattern: 1)!, second = UnsafeMutableRawPointer(bitPattern: 2)!
        let freed = Locked<[Int]>([])
        access.setSurface(first)
        #expect(access.retire(first) { freed.withValue { $0.append(1) } }, "an idle surface is freed on the spot")
        #expect(freed.current == [1])

        access.setSurface(first)
        access.enqueueWrite(Data([1]))
        #expect(entered.wait(timeout: .now() + 10) == .success)
        // A replacement view attaches before the old coordinator's clear (which then matches nothing).
        access.setSurface(second)
        #expect(!access.clearSurface(ifMatches: first))
        #expect(!access.retire(first) { freed.withValue { $0.append(10) } }, "the replaced surface is still in use")
        #expect(freed.current == [1])
        release.signal()
        try await eventually("the replaced surface to be freed") { freed.current == [1, 10] }
    }
}
