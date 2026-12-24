import Foundation
import Testing
@testable import ShepherdSessions
import ShepherdTestSupport

/// The real FSEvents stream over a scratch checkout: a build writing into `.build` and `node_modules`
/// must not deliver those events to the index (delivering them, on the index's own queue, is what made
/// the kernel drop the rest), while an ordinary edit arrives.
@Suite("Fleet FSEvents", .integrationTimeLimit)
struct FleetFSEventsTests {
    @Test func eventsInBuildFoldersNeverReachTheHandler() async throws {
        let base = try makeScratchDirectory("fsevents")
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("repo", isDirectory: true)
        for path in ["src", ".build/debug", "node_modules/pkg"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(path, isDirectory: true), withIntermediateDirectories: true)
        }
        let queue = DispatchQueue(label: "test.fsevents")
        let received = Locked<[FleetFSEvents.Event]>([])
        let stream = FleetFSEvents(root: FleetContentIndex.realPath(root.path), queue: queue) { events in
            received.withValue { $0.append(contentsOf: events) }
        }
        defer { stream.stop() }
        #expect(stream.start(since: nil))

        try Data("app\n".utf8).write(to: root.appendingPathComponent(".build/debug/app"))
        try Data("pkg\n".utf8).write(to: root.appendingPathComponent("node_modules/pkg/index.js"))
        try Data("source\n".utf8).write(to: root.appendingPathComponent("src/app.ts"))

        try await eventually("the source edit to be delivered") {
            received.current.contains { $0.path.hasSuffix("src/app.ts") }
        }
        stream.flush()
        queue.sync {}
        let paths = received.current.map(\.path)
        #expect(paths.contains { $0.hasSuffix("src/app.ts") }, "\(paths)")
        #expect(!paths.contains { $0.contains("/.build/") || $0.hasSuffix("/.build") }, "\(paths)")
        #expect(!paths.contains { $0.contains("/node_modules/") || $0.hasSuffix("/node_modules") }, "\(paths)")
    }

    /// FSEvents calls back on its own queue, so a callback can be on its way while `queue` stops the stream and drops it.
    /// It must not read the stream that is gone (Address Sanitizer, or `MallocScribble=1`, sees it if it does).
    @Test func aCallbackOnItsWayOutlivesTheStreamItWasFor() async throws {
        let base = try makeScratchDirectory("fsevents-stop")
        defer { try? FileManager.default.removeItem(at: base) }
        let root = FleetContentIndex.realPath(base.path)
        let queue = DispatchQueue(label: "test.fsevents")
        let entered = Locked(false), returned = DispatchSemaphore(value: 0), delivered = Locked(0), finished = Locked(false)
        let ours: @Sendable ([String]) -> Bool = { $0.contains { $0.hasPrefix(root) } }
        FleetFSEvents.beforeCallback = { paths in
            guard ours(paths), !entered.current else { return }
            entered.withValue { $0 = true }
            _ = returned.wait(timeout: .now() + 10)
        }
        FleetFSEvents.afterCallback = { if ours($0) { finished.withValue { $0 = true } } }
        defer { (FleetFSEvents.beforeCallback, FleetFSEvents.afterCallback) = (nil, nil) }
        var stream: FleetFSEvents? = FleetFSEvents(root: root, queue: queue) { events in delivered.withValue { $0 += events.count } }
        weak let gone = stream
        #expect(queue.sync { stream?.start(since: nil) } == true)
        try Data("source\n".utf8).write(to: base.appendingPathComponent("app.ts"))
        try await eventually("a callback on its way") { entered.current }

        queue.sync {
            stream?.stop()
            stream = nil
        }
        #expect(gone == nil)
        returned.signal()
        // The callback runs on with what it was given: wait for it to finish with it.
        try await eventually("the callback to finish") { finished.current }
        queue.sync {}
        #expect(delivered.current == 0)
    }
}
