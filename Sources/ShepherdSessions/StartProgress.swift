import Darwin
import Foundation

/// Whether a pi that has not served yet is still getting somewhere or is stuck (`NativeThreadCode.stalled`).
///
/// A slow start is not a stuck one: a pi reading a huge session file works the CPU the whole time, and says
/// nothing until it serves. So the signal is the process's own CPU time, sampled whenever a client asks: a
/// pi past `grace` that used less than `busyCPU` over the last `window` is stuck. Before pi exists, only the
/// time since the thread was first asked for counts (`stalledWithoutPi`).
struct StartProgress {
    struct Limits: Sendable {
        /// No start is called stuck sooner: node and the engine load in well under this.
        var grace: Duration = .seconds(3)
        /// The span the CPU use is read over.
        var window: Duration = .seconds(2)
        /// CPU over `window` that counts as working (5%). A pi waiting on nothing uses next to none.
        var busyCPU: Duration = .milliseconds(100)
        /// A thread asked for with no pi yet is stuck past this (the app or host never started one).
        var withoutPi: Duration = .seconds(5)
    }

    let began: ContinuousClock.Instant
    private var samples: [(at: ContinuousClock.Instant, cpu: Duration)] = []

    init(began: ContinuousClock.Instant) {
        self.began = began
    }

    /// Notes `cpu` (the process's CPU time so far, nil when it can't be read) and says whether the start is stuck.
    mutating func stalled(now: ContinuousClock.Instant, cpu: Duration?, limits: Limits = Limits()) -> Bool {
        // Unreadable (a pid gone or not ours): only time counts, as before pi exists.
        guard let cpu else { return now - began >= limits.withoutPi }
        samples.append((now, cpu))
        // The newest sample a full window old is the base; older ones are of no further use.
        if let baseIndex = samples.lastIndex(where: { now - $0.at >= limits.window }), baseIndex > 0 {
            samples.removeFirst(baseIndex)
        }
        guard now - began >= limits.grace, let base = samples.first, now - base.at >= limits.window else { return false }
        return cpu - base.cpu < limits.busyCPU
    }

    /// A thread asked for since `since` whose pi does not exist yet.
    static func stalledWithoutPi(since: ContinuousClock.Instant, now: ContinuousClock.Instant, limits: Limits = Limits()) -> Bool {
        now - since >= limits.withoutPi
    }

    /// `pid`'s CPU time so far (user and system), nil when it can't be read.
    static func cpuTime(of pid: pid_t) -> Duration? {
        guard pid > 0 else { return nil }
        var usage = rusage_info_v2()
        let result = withUnsafeMutablePointer(to: &usage) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) }
        }
        guard result == 0 else { return nil }
        // rusage times are in Mach absolute time units, not nanoseconds, on Apple silicon.
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let ticks = usage.ri_user_time + usage.ri_system_time
        let nanos = Double(ticks) * Double(timebase.numer) / Double(max(timebase.denom, 1))
        return .nanoseconds(Int64(nanos))
    }
}
