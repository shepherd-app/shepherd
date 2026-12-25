import Dispatch
import Foundation
import IOKit.pwr_mgt
import Testing
@testable import ShepherdSessions

@Suite("Mac idle-sleep assertion")
struct SleepAssertionTests {
    private final class FakeBackend: SleepAssertion.Backend {
        var onACPower = true
        var nextID: IOPMAssertionID = 100
        var acquired: [(id: IOPMAssertionID, reason: String)] = []
        var released: [IOPMAssertionID] = []
        var observerCancelled = false
        var triggerPowerChange: (@Sendable () -> Void)?

        func isOnACPower() -> Bool { onACPower }

        func acquire(reason: String) -> IOPMAssertionID? {
            let id = nextID
            nextID += 1
            acquired.append((id, reason))
            return id
        }

        func release(_ id: IOPMAssertionID) {
            released.append(id)
        }

        func observePowerChanges(queue: DispatchQueue, handler: @escaping @Sendable () -> Void) -> (() -> Void)? {
            triggerPowerChange = handler
            return { [weak self] in
                self?.observerCancelled = true
                self?.triggerPowerChange = nil
            }
        }
    }

    @Test func holdsOnlyWhileWorkingOnACAndReleasesOnIdle() {
        let backend = FakeBackend()
        let assertion = SleepAssertion(backend: backend)
        assertion.start(queue: DispatchQueue(label: "test.sleep"))

        #expect(!assertion.isHolding)
        #expect(backend.acquired.isEmpty)

        assertion.setWorking(true)
        #expect(assertion.isHolding)
        #expect(backend.acquired.count == 1)

        // Repeated working notifications must not leak extra assertions.
        assertion.setWorking(true)
        #expect(backend.acquired.count == 1)

        assertion.setWorking(false)
        #expect(!assertion.isHolding)
        #expect(backend.released == [100])
    }

    @Test func neverHoldsOnBatteryAndReactsToPowerSourceChanges() {
        let backend = FakeBackend()
        backend.onACPower = false
        let assertion = SleepAssertion(backend: backend)
        assertion.start(queue: DispatchQueue(label: "test.sleep"))

        // Working on battery acquires nothing.
        assertion.setWorking(true)
        #expect(!assertion.isHolding)
        #expect(backend.acquired.isEmpty)

        // Plugging in while working acquires immediately.
        backend.onACPower = true
        backend.triggerPowerChange?()
        #expect(assertion.isHolding)
        #expect(backend.acquired.map(\.id) == [100])

        // Unplugging while working releases immediately.
        backend.onACPower = false
        backend.triggerPowerChange?()
        #expect(!assertion.isHolding)
        #expect(backend.released == [100])
    }

    @Test func releasesAndStopsObservingOnQuit() {
        let backend = FakeBackend()
        let assertion = SleepAssertion(backend: backend)
        assertion.start(queue: DispatchQueue(label: "test.sleep"))

        assertion.setWorking(true)
        #expect(assertion.isHolding)

        assertion.stop()
        #expect(!assertion.isHolding)
        #expect(backend.released == [100])
        #expect(backend.observerCancelled)

        // Late working signals after stop must not re-acquire.
        assertion.setWorking(true)
        #expect(!assertion.isHolding)
        #expect(backend.acquired.count == 1)
    }
}
