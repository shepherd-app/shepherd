import Dispatch
import Foundation
import IOKit.ps
import IOKit.pwr_mgt
import notify

/// Holds a macOS `PreventUserIdleSystemSleep` assertion while at least one thread is working
/// and the Mac is plugged in (AC power). Releases immediately when work ends, on battery, or on quit.
/// Owned by `SessionServer.queue`.
final class SleepAssertion {
    protocol Backend: AnyObject {
        func isOnACPower() -> Bool
        func acquire(reason: String) -> IOPMAssertionID?
        func release(_ id: IOPMAssertionID)
        func observePowerChanges(queue: DispatchQueue, handler: @escaping @Sendable () -> Void) -> (() -> Void)?
    }

    final class SystemBackend: Backend {
        func isOnACPower() -> Bool {
            guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
                  let source = IOPSGetProvidingPowerSourceType(info)?.takeRetainedValue() as String? else {
                // Desktop Macs without a battery report no power sources; treat as plugged in.
                return true
            }
            return source == kIOPMACPowerKey
        }

        func acquire(reason: String) -> IOPMAssertionID? {
            var id: IOPMAssertionID = 0
            let status = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                reason as CFString,
                &id
            )
            return status == kIOReturnSuccess ? id : nil
        }

        func release(_ id: IOPMAssertionID) {
            _ = IOPMAssertionRelease(id)
        }

        func observePowerChanges(queue: DispatchQueue, handler: @escaping @Sendable () -> Void) -> (() -> Void)? {
            var token: Int32 = 0
            let status = notify_register_dispatch(kIOPSNotifyPowerSource, &token, queue) { _ in
                handler()
            }
            guard status == NOTIFY_STATUS_OK else { return nil }
            return { _ = notify_cancel(token) }
        }
    }

    private let backend: any Backend
    private let reason: String
    private var working = false
    private var stopped = false
    private var assertionID: IOPMAssertionID?
    private var cancelObserver: (() -> Void)?

    var isHolding: Bool { assertionID != nil }

    init(backend: any Backend = SystemBackend(), reason: String = "Shepherd thread is working") {
        self.backend = backend
        self.reason = reason
    }

    func start(queue: DispatchQueue) {
        stopped = false
        if cancelObserver == nil {
            cancelObserver = backend.observePowerChanges(queue: queue) { [weak self] in
                self?.powerSourceChanged()
            }
        }
        reconcile()
    }

    func setWorking(_ isWorking: Bool) {
        working = isWorking
        reconcile()
    }

    func powerSourceChanged() {
        reconcile()
    }

    func stop() {
        stopped = true
        working = false
        cancelObserver?()
        cancelObserver = nil
        reconcile()
    }

    deinit {
        if let id = assertionID {
            backend.release(id)
        }
        cancelObserver?()
    }

    private func reconcile() {
        let shouldHold = !stopped && working && backend.isOnACPower()
        if shouldHold {
            if assertionID == nil {
                assertionID = backend.acquire(reason: reason)
            }
        } else if let id = assertionID {
            backend.release(id)
            assertionID = nil
        }
    }
}
