import Foundation
import Observation
import ShepherdProtocol

/// Dictation's settings on this device, saved as they change. One for the app (`shared`); a test or preview passes its
/// own defaults.
@MainActor @Observable
public final class DictationPreferences {
    public static let shared = DictationPreferences()
    public static let defaultsKey = "shepherd.dictation"

    public var settings: DictationSettings {
        didSet {
            guard settings != oldValue else { return }
            if let data = try? JSONEncoder().encode(settings) { store.set(data, forKey: Self.defaultsKey) }
        }
    }

    @ObservationIgnored private let store: UserDefaults

    public init(store: UserDefaults = .standard) {
        self.store = store
        settings = store.data(forKey: Self.defaultsKey).flatMap { try? JSONDecoder().decode(DictationSettings.self, from: $0) }
            ?? DictationSettings()
    }

    // MARK: The shared vocabulary

    /// The person edited the list here: it is used at once, and waits to reach the hosts (`syncVocabulary`).
    public func editVocabulary(_ words: [String]) {
        settings.vocabulary = DictationVocabulary.normalized(words)
        settings.vocabularySentTo = []
    }

    /// Brings `host`'s list and this device's together through `call` (the host's `RemoteRequest.dictation`): an edit
    /// made here that hasn't reached the host goes to it; otherwise the host's list comes here. A host that can't be
    /// reached changes nothing, so dictation keeps the last list it knew. `primary`: the host's list is this device's own
    /// (the Mac's own host; every host for a phone, whose Settings edits them all).
    public func syncVocabulary(host: String, primary: Bool = true,
                               call: (RemoteDictationRequest) async throws -> DictationVocabulary) async {
        let waiting = settings.vocabularySentTo.map { !$0.contains(host) } ?? false
        let request: RemoteDictationRequest = waiting ? .setWords(settings.vocabulary) : .fetch
        guard let answer = try? await call(request) else { return }
        settings.hostVocabularies[host] = answer.words
        if waiting { settings.vocabularySentTo?.append(host) }
        // A host that has this device's edit is the truth from then on: a later change from another client comes here.
        if primary { settings.vocabulary = answer.words }
    }
}

/// Parakeet on this device, as Settings shows it: not there yet (with what Download fetches), downloading (how far,
/// how long is left, Cancel), or there (its size). Download runs here, never in the composer, and goes on while
/// Settings is closed; dictation works the moment it lands.
@MainActor @Observable
public final class ParakeetDownload {
    /// The app's; a fixture puts in one with the state it draws.
    public static var shared = ParakeetDownload()

    public enum State: Equatable, Sendable {
        case notDownloaded
        case downloading(done: Int64, total: Int64, secondsLeft: TimeInterval?)
        case installed(bytes: Int64)
        /// The last download stopped: why, and Download tries again.
        case failed(String)
    }

    public private(set) var state: State = .notDownloaded
    public var installed: Bool { if case .installed = state { true } else { false } }
    public var downloading: Bool { if case .downloading = state { true } else { false } }

    @ObservationIgnored public let root: URL
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var watcher: Task<Void, Never>?
    /// Bumped by each Download and Cancel: a download, a progress reading or a disk check from before it changes nothing.
    @ObservationIgnored private var generation = 0
    /// Whether `state` has been read from disk yet (`refresh`); until then a press checks once.
    @ObservationIgnored public private(set) var known = false
    /// Bytes on disk and when, for the rate.
    @ObservationIgnored private var samples: [(time: Date, bytes: Int64)] = []
    /// What Download runs: the real fetch, or a test's.
    @ObservationIgnored private let fetch: @Sendable (URL) async throws -> Void
    /// How long between progress readings.
    @ObservationIgnored private let pace: Duration

    /// A preview passes its own `state`, which then stays as given.
    @ObservationIgnored private let fixed: Bool

    public init(root: URL = ParakeetModel.directory(), state: State? = nil,
                fetch: @escaping @Sendable (URL) async throws -> Void = { try await ParakeetModel.download(into: $0) },
                pace: Duration = .milliseconds(500)) {
        self.root = root
        self.fetch = fetch
        self.pace = pace
        fixed = state != nil
        if let state {
            self.state = state
            known = true
        } else {
            refresh()
        }
    }

    /// Whether Parakeet is on this device, read from the cached state: no disk work, unless nothing was read yet.
    public var isInstalled: Bool {
        if !known, !fixed {
            known = true
            if ParakeetModel.isInstalled(in: root) { state = .installed(bytes: ParakeetModel.downloadBytes) }
        }
        return installed
    }

    /// Reads what is on disk, off the main actor (the files' sizes are a walk of the folder).
    public func refresh() {
        guard !downloading, !fixed else { return }
        let root = root, generation = generation
        Task { [weak self] in
            let found = await Task.detached(priority: .utility) { () -> Int64? in
                ParakeetModel.isInstalled(in: root) ? ParakeetModel.bytesOnDisk(in: root) : nil
            }.value
            guard let self, self.generation == generation, !self.downloading else { return }
            self.known = true
            self.state = found.map { .installed(bytes: $0) } ?? (self.state.isFailure ? self.state : .notDownloaded)
        }
    }

    public func download() {
        guard task == nil, !installed else { return }
        generation += 1
        let generation = generation, root = root, fetch = fetch, pace = pace
        samples = []
        state = .downloading(done: 0, total: ParakeetModel.downloadBytes, secondsLeft: nil)
        watcher = Task { [weak self] in
            while !Task.isCancelled {
                let bytes = await Task.detached(priority: .utility) { ParakeetModel.bytesOnDisk(in: root) }.value
                guard let self, self.generation == generation else { return }
                self.progressed(bytes)
                try? await Task.sleep(for: pace)
            }
        }
        task = Task { [weak self] in
            let outcome: Result<Void, Error>
            do {
                // Nonisolated: it runs off the main actor, and cancelling `task` stops it.
                try await fetch(root)
                outcome = .success(())
            } catch {
                outcome = .failure(error)
            }
            self?.finished(outcome, generation: generation)
        }
    }

    /// Stops the download. What was fetched stays on disk, so the next Download picks up from it.
    public func cancel() {
        generation += 1
        task?.cancel()
        watcher?.cancel()
        task = nil
        watcher = nil
        state = .notDownloaded
    }

    private func progressed(_ bytes: Int64) {
        guard case .downloading(_, let total, _) = state else { return }
        let now = Date()
        samples.append((now, bytes))
        samples.removeAll { now.timeIntervalSince($0.time) > 20 }
        var left: TimeInterval?
        if let first = samples.first, now.timeIntervalSince(first.time) >= 2, bytes > first.bytes {
            let rate = Double(bytes - first.bytes) / now.timeIntervalSince(first.time)
            left = Double(max(0, total - bytes)) / rate
        }
        state = .downloading(done: min(bytes, total), total: total, secondsLeft: left)
    }

    /// A download ended: only the current one's outcome counts.
    private func finished(_ outcome: Result<Void, Error>, generation: Int) {
        guard generation == self.generation else { return }
        watcher?.cancel()
        watcher = nil
        task = nil
        known = true
        switch outcome {
        case .success:
            state = .installed(bytes: ParakeetModel.downloadBytes)
            // Its real size, read off the main actor.
            let root = root
            Task { [weak self] in
                let bytes = await Task.detached(priority: .utility) { ParakeetModel.bytesOnDisk(in: root) }.value
                guard let self, self.generation == generation, self.installed, bytes > 0 else { return }
                self.state = .installed(bytes: bytes)
            }
        case .failure(let error):
            state = error is CancellationError ? .notDownloaded
                : .failed("The download stopped: \(error.localizedDescription) Download tries again from where it stopped.")
        }
    }
}

private extension ParakeetDownload.State {
    var isFailure: Bool { if case .failed = self { true } else { false } }
}
