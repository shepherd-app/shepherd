import CoreServices
import Foundation

/// Tells the sync when a file it keeps in step changes behind its back: pi rewriting
/// `settings.json`, a hand edit of an instruction file. It watches each file and the folder it is
/// in (an atomic write replaces the file, and the folder is what notices), waits out a burst of
/// events (300 ms), and calls `onChange` on the server queue. It never reads or compares anything:
/// the materializer compares content, so its own writes cost one scan and no op. A whole folder
/// (a skill, an extension someone is working on) is watched with one FSEvents stream, so a save at
/// any depth is noticed without a descriptor for every folder under it.
final class FleetWatcher {
    static let debounce: TimeInterval = 0.3
    /// Tests: runs on `streamQueue`, with the folders watched, just before the stream is registered, as a slow answer from the
    /// file system events service would hold it.
    nonisolated(unsafe) static var beforeRegisteringStream: (([String]) -> Void)?

    private let queue: DispatchQueue
    private let onChange: () -> Void
    private var targets: Set<URL> = []
    private var sources: [URL: DispatchSourceFileSystemObject] = [:]
    private let closing = DispatchGroup()
    private var trees: [URL] = []
    /// Registers and removes the events stream (`watch(trees:)`); `stream` is its own.
    private let streamQueue = DispatchQueue(label: "shepherd.fleet.watcher.stream", qos: .utility)
    private var stream: FSEventStreamRef?
    private var pendingFire: DispatchWorkItem?
    private var stopped = false

    init(queue: DispatchQueue, onChange: @escaping () -> Void) {
        self.queue = queue
        self.onChange = onChange
    }

    /// Watches `file` and its folder, which is created if it isn't there. `folder: false` watches the file
    /// alone (one that exists and is replaced by rename, like a git config: the old file's end is the
    /// event), for a folder too busy to be worth an event per write.
    func watch(file: URL, folder: Bool = true) {
        guard !stopped else { return }
        if folder {
            let parent = file.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            targets.insert(parent)
            arm(parent)
        }
        targets.insert(file)
        arm(file)
    }

    /// Watches every folder in `folders` and everything under it, replacing the folders watched before.
    /// A folder that isn't there is made (a skills folder nothing was installed in yet). Every call into the file system events
    /// service (the stream's registration, even asking it for the current event id) waits for its answer, which a Mac busy writing
    /// files (many agents at work) can hold for seconds, and everything the server does, the app's first hello included, waits
    /// behind anything that holds the server queue. So the stream is registered on `streamQueue`, and once it is, a change is
    /// looked for that the watched folders may have had before it was (`fired`).
    func watch(trees folders: [URL]) {
        let wanted = Array(Set(folders.map { $0.standardizedFileURL.path })).sorted().map { URL(fileURLWithPath: $0, isDirectory: true) }
        guard wanted != trees, !stopped else { return }
        trees = wanted
        guard !wanted.isEmpty else {
            streamQueue.async { [self] in stopStream() }
            return
        }
        for folder in wanted { try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let paths = wanted.map { $0.resolvingSymlinksInPath().path } as CFArray
        streamQueue.async { [self] in
            stopStream()
            let target = Unmanaged.passRetained(Target(self))
            var context = FSEventStreamContext(version: 0, info: target.toOpaque(), retain: nil,
                                               release: { Unmanaged<Target>.fromOpaque($0!).release() }, copyDescription: nil)
            let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
                guard let info else { return }
                Unmanaged<Target>.fromOpaque(info).takeUnretainedValue().watcher?.fired()
            }
            guard let stream = FSEventStreamCreate(nil, callback, &context, paths, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.1,
                                                   FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)) else {
                target.release()
                return
            }
            FSEventStreamSetDispatchQueue(stream, queue)
            Self.beforeRegisteringStream?(wanted.map(\.path))
            FSEventStreamStart(stream)
            self.stream = stream
            // What changed between the caller's look at the folders and the stream's start is in no event.
            queue.async { [weak self] in self?.fired() }
        }
    }

    /// The stream's reference to its watcher, which the stream owns, so an event in flight as the watcher goes finds none.
    private final class Target {
        weak var watcher: FleetWatcher?
        init(_ watcher: FleetWatcher) { self.watcher = watcher }
    }

    /// `streamQueue` only.
    private func stopStream() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    func stop() {
        stopped = true
        pendingFire?.cancel()
        sources.values.forEach(cancel)
        sources = [:]
        trees = []
        streamQueue.async { [self] in stopStream() }
    }

    deinit { stopStream() }

    private func arm(_ url: URL) {
        guard sources[url] == nil else { return }
        let fd = open(url.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .extend, .delete, .rename, .attrib, .link], queue: queue)
        source.setEventHandler { [weak self] in self?.fired() }
        source.setCancelHandler { [weak self, closing] in
            close(fd)
            if let self, !self.stopped {
                self.sources[url] = nil
                self.arm(url)
            }
            closing.leave()
        }
        sources[url] = source
        source.activate()
    }

    private func cancel(_ source: DispatchSourceFileSystemObject) {
        guard !source.isCancelled else { return }
        closing.enter()
        source.cancel()
    }

    private func refreshSources() {
        for url in targets {
            guard let source = sources[url] else {
                arm(url) // A folder event can be the first sign of a file that did not exist.
                continue
            }
            // An atomic save or a replaced parent can leave the source watching an old inode.
            var current = stat(), watched = stat()
            if stat(url.path, &current) != 0 || fstat(source.handle, &watched) != 0
                || current.st_dev != watched.st_dev || current.st_ino != watched.st_ino {
                cancel(source) // The cancel handler closes the descriptor before reopening the path.
            }
        }
    }

    private func fired() {
        guard !stopped else { return }
        pendingFire?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.stopped else { return }
            self.refreshSources()
            // Wait for replacements to open, then scan in a later queue turn so the sources can register first.
            self.closing.notify(queue: self.queue) { [weak self] in
                guard let self, !self.stopped else { return }
                self.onChange()
            }
        }
        pendingFire = work
        queue.asyncAfter(deadline: .now() + Self.debounce, execute: work)
    }
}
