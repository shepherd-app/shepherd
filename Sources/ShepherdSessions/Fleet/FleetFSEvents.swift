import CoreServices
import Darwin
import Foundation
import ShepherdRemote

/// One FSEvents stream over a checkout (slice 4b): file level events with their ids, replayed from a saved
/// id after a restart, and every flag that says events were lost or the root moved handed to the index to act
/// on. The index owns what the events mean; this only delivers them.
///
/// Events inside build folders never reach the handler: a build writes thousands of files a second,
/// and delivering them (or blocking this stream's queue on the index's work) is what makes the kernel
/// drop events outright. The callback runs on its own queue and only hops what passes to `queue`, so a
/// rescan on `queue` never stalls delivery. What was missed inside a build folder is found by the
/// index's catch-up, which every dispatch runs. The build folders at the root are excluded from the stream
/// itself (`streamExclusions`); nested ones are dropped where they enter its delivery.
///
/// `handler` runs on `queue`. FSEvents reports real paths (`/private/var/...` for a `/var/...` folder), so the
/// root given is resolved first and `root` is what events are relative to.
final class FleetFSEvents {
    struct Event: Equatable {
        var path: String
        var flags: FSEventStreamEventFlags
        var id: FSEventStreamEventId

        private func has(_ flag: Int) -> Bool { flags & UInt32(flag) != 0 }
        /// Events under `path` were coalesced or dropped (by the kernel or the user space buffer): look at the whole directory again.
        var mustScan: Bool { has(kFSEventStreamEventFlagMustScanSubDirs) }
        var dropped: Bool { has(kFSEventStreamEventFlagUserDropped) || has(kFSEventStreamEventFlagKernelDropped) }
        /// The root, or a folder above it, was renamed or removed.
        var rootChanged: Bool { has(kFSEventStreamEventFlagRootChanged) }
        /// The ids restarted from zero: nothing saved before is comparable.
        var idsWrapped: Bool { has(kFSEventStreamEventFlagEventIdsWrapped) }
        var isDirectory: Bool { has(kFSEventStreamEventFlagItemIsDir) }
        var isMount: Bool { has(kFSEventStreamEventFlagMount) || has(kFSEventStreamEventFlagUnmount) }
    }

    let root: String
    private let queue: DispatchQueue
    /// FSEvents calls back here, never on `queue`: filtering and hopping are all it does, so the kernel's
    /// buffer drains even while `queue` is busy rescanning.
    private let deliveryQueue = DispatchQueue(label: "shepherd.fleet.fsevents.delivery", qos: .utility)
    private let latency: TimeInterval
    private let excludedDirectoryNames: Set<String>
    private let handler: ([Event]) -> Void
    private var stream: FSEventStreamRef?
    private var rootTimer: DispatchSourceTimer?
    private var identity: RootIdentity?

    private struct RootIdentity: Equatable {
        let device: dev_t
        let inode: ino_t

        init?(_ path: String) {
            var info = stat()
            guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
            (device, inode) = (info.st_dev, info.st_ino)
        }
    }

    #if DEBUG
    /// Tests: run in the stream's callback, with the paths it was told, before it looks at its owner and once it is done,
    /// so a test can stop the stream while a callback is on its way. Set before `start`: the stream takes its own copy,
    /// so its delivery queue reads nothing that can still change.
    var beforeCallback: (@Sendable ([String]) -> Void)?
    var afterCallback: (@Sendable ([String]) -> Void)?
    #endif
    /// Tests: events are received and thrown away, the way a dropped one is, so a test can make an index drift.
    var isDropping: Bool {
        get { lock.withLock { dropping } }
        set { lock.withLock { dropping = newValue } }
    }
    /// Tests: events received and thrown away while `isDropping`.
    var droppedEvents: Int { lock.withLock { dropped } }
    private let lock = NSLock()
    private var dropping = false
    private var dropped = 0

    /// Directory names whose events are not delivered: compiler and package-manager output.
    /// A name matching a component of the path relative to the root.
    static let excludedDirectoryNames: Set<String> = [".build", "DerivedData", "build", "node_modules",
        "target", ".gradle", ".next", ".turbo", ".venv", "venv"]

    /// The build folders at the root that FSEvents leaves out before it sends anything. It takes at most eight paths.
    static func streamExclusions(root: String) -> [String] {
        [".build", "DerivedData", "build", "node_modules", "target", ".next", ".venv", ".gradle"].map { "\(root)/\($0)" }
    }

    /// Whether `path` is inside a build folder under `root`. The root itself, and paths outside it
    /// (a root-changed event names the root or an ancestor), are never excluded.
    static func isExcluded(_ path: String, root: String, names: Set<String>) -> Bool {
        guard path.hasPrefix(root + "/") else { return false }
        return path.dropFirst(root.count + 1).split(separator: "/").contains { names.contains(String($0)) }
    }

    init(root: String, queue: DispatchQueue, latency: TimeInterval = 0.05,
         excludedDirectoryNames: Set<String> = FleetFSEvents.excludedDirectoryNames,
         handler: @escaping ([Event]) -> Void) {
        self.root = root
        self.identity = RootIdentity(root)
        self.queue = queue
        self.latency = latency
        self.excludedDirectoryNames = excludedDirectoryNames
        self.handler = handler
    }

    /// The newest id the system has handed out: the point a scan that starts now is current as of.
    static func currentEventID() -> UInt64 { FSEventsGetCurrentEventId() }

    /// The id of the volume's journal `path` is on. Ids saved against another journal mean nothing.
    static func volumeID(of path: String) -> String? {
        var info = stat()
        guard stat(path, &info) == 0, let uuid = FSEventsCopyUUIDForDevice(info.st_dev) else { return nil }
        return CFUUIDCreateString(nil, uuid) as String?
    }

    /// Starts delivering events from `since` (everything the journal still holds after it, then live ones) or from now.
    @discardableResult
    func start(since: UInt64?) -> Bool {
        guard stream == nil else { return true }
        // WatchRoot opens every ancestor of every root. Check the root by name instead. A quiet stream
        // may never report a rename of an ancestor, so also check it on a timer without holding an fd.
        if rootTimer == nil {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + .seconds(2), repeating: .seconds(2), leeway: .seconds(1))
            timer.setEventHandler { [weak self] in self?.checkRoot() }
            timer.activate()
            rootTimer = timer
        }
        let target = Unmanaged.passRetained(Target(self))
        var context = FSEventStreamContext(version: 0, info: target.toOpaque(), retain: nil,
                                           release: { Unmanaged<Target>.fromOpaque($0!).release() }, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, ids in
            guard let info else { return }
            let names = unsafeBitCast(paths, to: CFArray.self) as? [String] ?? []
            let target = Unmanaged<Target>.fromOpaque(info).takeUnretainedValue()
            #if DEBUG
            target.beforeCallback?(names)
            defer { target.afterCallback?(names) }
            #endif
            var events: [Event] = []
            events.reserveCapacity(count)
            for index in 0..<min(count, names.count) { events.append(Event(path: names[index], flags: flags[index], id: ids[index])) }
            let kept = events.filter { !FleetFSEvents.isExcluded($0.path, root: target.root, names: target.excludedDirectoryNames) }
            guard !kept.isEmpty else { return }
            target.queue.async { target.owner?.deliver(kept) }
        }
        let options = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagUseCFTypes
        guard let stream = FSEventStreamCreate(nil, callback, &context, [root] as CFArray, since ?? FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                                               latency, FSEventStreamCreateFlags(options)) else {
            target.release()
            return false
        }
        let exclusions = Self.streamExclusions(root: root).filter(isExcluded)
        if !exclusions.isEmpty, !FSEventStreamSetExclusionPaths(stream, exclusions as CFArray) {
            ShepherdLog.warning("file events: build folders under \(root) could not be excluded")
        }
        FSEventStreamSetDispatchQueue(stream, deliveryQueue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return false
        }
        self.stream = stream
        return true
    }

    /// What the stream's callback works from: the stream owns it, so a callback already on its way when the stream is
    /// stopped and its owner dropped reads nothing of the owner's, and delivers to no one.
    private final class Target {
        let root: String
        let queue: DispatchQueue
        let excludedDirectoryNames: Set<String>
        weak var owner: FleetFSEvents?
        #if DEBUG
        let beforeCallback: (@Sendable ([String]) -> Void)?
        let afterCallback: (@Sendable ([String]) -> Void)?
        #endif

        init(_ owner: FleetFSEvents) {
            (root, queue, excludedDirectoryNames) = (owner.root, owner.queue, owner.excludedDirectoryNames)
            self.owner = owner
            #if DEBUG
            (beforeCallback, afterCallback) = (owner.beforeCallback, owner.afterCallback)
            #endif
        }
    }

    private func isExcluded(_ path: String) -> Bool {
        Self.isExcluded(path, root: root, names: excludedDirectoryNames)
    }

    private func deliver(_ events: [Event]) {
        guard !events.isEmpty else { return }
        let drop = lock.withLock { () -> Bool in if dropping { dropped += events.count }; return dropping }
        if drop { return }
        if let change = rootChange() { handler([change] + events) } else { handler(events) }
    }

    func checkRoot() {
        if let change = rootChange() { handler([change]) }
    }

    private func rootChange() -> Event? {
        let current = RootIdentity(root)
        guard current != identity else { return nil }
        identity = current
        return Event(path: root, flags: UInt32(kFSEventStreamEventFlagRootChanged), id: 0)
    }

    /// Delivers the events the system already has for the root, then returns. Never from the stream's own queue.
    func flush() {
        if let stream { FSEventStreamFlushSync(stream) }
    }

    /// The newest id the stream has delivered, or nil when it isn't running.
    var latestEventID: UInt64? { stream.map { FSEventStreamGetLatestEventId($0) } }

    func stop() {
        rootTimer?.cancel()
        rootTimer = nil
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    deinit { stop() }
}
