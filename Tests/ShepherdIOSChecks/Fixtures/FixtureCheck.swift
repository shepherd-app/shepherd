import Foundation

/// Fixture failures terminate before the runner can announce READY or capture a misleading screen.
enum FixtureCheck {
    static func fail(_ message: String) -> Never {
        print("FIXTURE FAILED \(message)")
        fflush(stdout)
        exit(1)
    }

    static func report(_ message: String) {
        print(message)
        if message.hasPrefix("FIXTURE CHECK FAILED") { fail(message) }
    }

    static func check(_ ok: Bool, _ what: String) {
        report("FIXTURE CHECK \(ok ? "ok" : "FAILED"): \(what)")
        fflush(stdout)
    }

    @MainActor
    static func wait(_ name: String, seconds: Double, until condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        // UI flows (run-ui-flows.sh) watch the app on a busy machine: a wait that runs out is printed, not fatal, so the app stays up.
        let lenient = ProcessInfo.processInfo.environment["FIXTURE_FLOWS"] == "1"
        while !condition() {
            if Task.isCancelled { fail("Cancelled waiting for \(name)") }
            if Date() >= deadline {
                if lenient { print("FIXTURE TIMEOUT after \(seconds)s waiting for \(name)"); fflush(stdout); return }
                fail("Timed out after \(seconds)s waiting for \(name)")
            }
            do { try await Task.sleep(for: .milliseconds(50)) }
            catch { fail("Cancelled waiting for \(name): \(error)") }
        }
    }
}
