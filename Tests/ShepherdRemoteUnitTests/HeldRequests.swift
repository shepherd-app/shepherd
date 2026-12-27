/// A fake host that answers nothing until told to: what was asked, in order, and how many wait at once.
actor HeldRequests {
    private(set) var asked: [String] = []
    private(set) var peak = 0
    private var waiting: [String: CheckedContinuation<Void, any Error>] = [:]
    private var watchers: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    var held: Int { waiting.count }

    /// Waits for `answer(key)`; throws as soon as its task is cancelled.
    func hold(_ key: String) async throws {
        asked.append(key)
        try await withTaskCancellationHandler {
            try await self.suspend(key)
        } onCancel: {
            Task { await self.cancel(key) }
        }
    }

    private func suspend(_ key: String) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            guard !Task.isCancelled else { return continuation.resume(throwing: CancellationError()) }
            waiting[key] = continuation
            peak = max(peak, waiting.count)
            let ready = watchers.filter { $0.count <= waiting.count }
            watchers.removeAll { $0.count <= waiting.count }
            for watcher in ready { watcher.continuation.resume() }
        }
    }

    func answer(_ key: String) { waiting.removeValue(forKey: key)?.resume() }

    private func cancel(_ key: String) { waiting.removeValue(forKey: key)?.resume(throwing: CancellationError()) }

    /// Returns once `count` requests wait at the same time.
    func waitUntilHolding(_ count: Int) async {
        guard waiting.count < count else { return }
        await withCheckedContinuation { watchers.append((count, $0)) }
    }
}
