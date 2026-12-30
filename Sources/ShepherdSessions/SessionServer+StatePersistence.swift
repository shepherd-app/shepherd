import Foundation
import os
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

extension SessionServer {
    /// Far past what starting every thread of a large dispatch at once queues: there is no limit on threads for this to become one.
    static let maximumStateWrites = 1024
    static let maximumStateWriteAttempts = 8
    enum MetadataKind: Equatable { case failure, session, name }
    struct MetadataMutation {
        var agent: AgentID
        var kind: MetadataKind
        var epoch: UInt64
        var mutate: @Sendable (inout ShepherdState) throws -> Void
        var completed: () -> Void
    }

    /// At most one deferred intent per field per live owner, not a second write queue. Once a
    /// FIFO slot opens it uses exactly the same version-fenced writer as an awaited UI mutation.
    func scheduleMetadataMutation(agent: AgentID, kind: MetadataKind,
                                  _ mutate: @escaping @Sendable (inout ShepherdState) throws -> Void,
                                  completed: @escaping () -> Void = {}) {
        guard store.state.agents.contains(where: { $0.id == agent }) else { return }
        pendingMetadata.removeAll { $0.agent == agent && $0.kind == kind }
        pendingMetadata.append(.init(agent: agent, kind: kind, epoch: logicalProjectEpoch, mutate: mutate, completed: completed))
        drainMetadataMutations()
    }

    func drainMetadataMutations() {
        let live = Set(store.state.agents.map(\.id))
        let obsolete = pendingMetadata.filter { !live.contains($0.agent) || $0.epoch != logicalProjectEpoch }
        pendingMetadata.removeAll { !live.contains($0.agent) || $0.epoch != logicalProjectEpoch }
        obsolete.forEach { $0.completed() }
        failureIntents = failureIntents.filter { live.contains($0.key) }
        // Half the slots at most: a burst of background records must not refuse a person's save.
        while stateWritesInFlight < Self.maximumStateWrites / 2, !pendingMetadata.isEmpty {
            let pending = pendingMetadata.removeFirst()
            scheduleStateMutation(pending.mutate) { result in
                if case .failure(let error) = result {
                    ShepherdLog.warning("Could not persist agent metadata: \(error)")
                }
                pending.completed()
            }
        }
    }

    static let storageSignposter = OSSignposter(subsystem: "com.shepherd.app", category: "Storage")

    /// Guarded mutations stage on the file queue, in arrival order. Preparation has no effects
    /// and finds indices in current state. Commit effects run on the server queue before ack.
    func mutateStateOffQueue(_ mutate: @escaping @Sendable (inout ShepherdState) throws -> Void,
                            willCommit: @escaping () throws -> Void = {},
                            didCommit: @escaping (ShepherdState) -> Void = { _ in }) async throws {
        let progress = Progress(totalUnitCount: 1)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    self.scheduleStateMutation(mutate, cancelled: { progress.isCancelled }, willCommit: willCommit, didCommit: didCommit) { continuation.resume(with: $0) }
                }
            }
        } onCancel: { progress.cancel() }
    }

    /// `mutateStateOffQueue` for a mutation that answers with what it decided, such as the space it
    /// updated. The mutation runs again on every conflicting retry; the value returned is the one
    /// from the run that committed (or found nothing to change).
    func commitStateOffQueue<T: Sendable>(_ mutate: @escaping @Sendable (inout ShepherdState) throws -> T) async throws -> T {
        let result = OSAllocatedUnfairLock<T?>(initialState: nil)
        try await mutateStateOffQueue { state in
            let value = try mutate(&state)
            result.withLock { $0 = value }
        }
        guard let value = result.withLock({ $0 }) else { throw SessionServerError.persistFailed("Workspace save did not run.") }
        return value
    }

    /// Server-queue callers join the same bounded FIFO without spawning unordered admission tasks.
    func scheduleStateMutation(_ mutate: @escaping @Sendable (inout ShepherdState) throws -> Void,
                               cancelled: @escaping @Sendable () -> Bool = { false },
                               willCommit: @escaping () throws -> Void = {},
                               didCommit: @escaping (ShepherdState) -> Void = { _ in },
                               completion: @escaping (Result<Void, Error>) -> Void) {
        do {
            try requireStarted()
            guard stateWritesInFlight < Self.maximumStateWrites else {
                throw SessionServerError.persistFailed("Too many pending workspace saves. Retry shortly.")
            }
            let epoch = logicalProjectEpoch
            stateWriteQueue.append {
                Task {
                    let result: Result<Void, Error>
                    do {
                        try await self.performStateWrite(epoch: epoch, mutate: mutate, cancelled: cancelled, willCommit: willCommit, didCommit: didCommit)
                        result = .success(())
                    } catch { result = .failure(error) }
                    self.queue.async {
                        completion(result)
                        self.stateWriteQueue.removeFirst()
                        self.stateWriteQueue.first?()
                        self.drainMetadataMutations()
                    }
                }
            }
            if stateWriteQueue.count == 1 { stateWriteQueue[0]() }
        } catch { completion(.failure(error)) }
    }

    private func performStateWrite(epoch: UInt64,
                                   mutate: @escaping @Sendable (inout ShepherdState) throws -> Void,
                                   cancelled: @escaping @Sendable () -> Bool,
                                   willCommit: @escaping () throws -> Void,
                                   didCommit: @escaping (ShepherdState) -> Void) async throws {
        for attempt in 0..<Self.maximumStateWriteAttempts {
            try Task.checkCancellation()
            // Project runtime writes (`updateRuntimeProject`) commit on their own turn and can win every race against this one,
            // as many Project workers settling at once do. After a lost race, retry inside their turn, so nothing commits between.
            let holdsProjectWriter = attempt > 0
            if holdsProjectWriter { try await acquireProjectRuntimeWriter(bounded: false) }
            defer { if holdsProjectWriter { releaseProjectRuntimeWriter() } }
            let preparation = try await enqueue { () -> (ShepherdState, ShepherdState, UInt64, URL, Bool, LegacyProjectFreeze?)? in
                if cancelled() { throw CancellationError() }
                try self.requireStarted()
                do { try self.store.requireWritable() }
                catch { throw SessionServerError.persistFailed(String(describing: error)) }
                guard self.logicalProjectEpoch == epoch else { throw SessionServerError.persistFailed("Workspace restarted while saving.") }
                guard !self.projectFolderOperation else { throw ProjectFileError("project_busy", "A project folder operation is in progress. Retry after it completes.") }
                let before = self.store.state
                var candidate = before
                try mutate(&candidate)
                Self.reconcileProjectAutomations(&candidate, before: before)
                guard candidate != before else { return nil }
                let version = self.store.version
                self.stateWritePrepared?()
                return (before, candidate, version, self.store.url, !self.store.historyPrepared, self.store.legacyFreeze)
            }
            guard let (before, candidate, version, url, prepareHistory, freeze) = preparation else { return }
            let staged: StateStore.LogicalProjectsStage
            do {
                staged = try await withCheckedThrowingContinuation { continuation in
                    logicalProjectFiles.async {
                        let phase = Self.storageSignposter.beginInterval("State staging", id: Self.storageSignposter.makeSignpostID())
                        defer { Self.storageSignposter.endInterval("State staging", phase) }
                        do { continuation.resume(returning: try StateStore.stageUpdate(candidate, before: before, at: url, prepareHistory: prepareHistory, freeze: freeze)) }
                        catch { continuation.resume(throwing: error) }
                    }
                }
            } catch { throw SessionServerError.persistFailed(String(describing: error)) }
            // Unique staging files are consumed by rename or removed on every failure/conflict.
            defer { _ = unlink(staged.url.path) }
            try Task.checkCancellation()
            let committed = try await enqueue {
                if cancelled() { throw CancellationError() }
                try self.requireStarted()
                guard self.logicalProjectEpoch == epoch else { throw SessionServerError.persistFailed("Workspace restarted while saving.") }
                guard !self.projectFolderOperation else { throw ProjectFileError("project_busy", "A project folder operation is in progress. Retry after it completes.") }
                guard self.store.version == version else { return false }
                // Process/session authority can change without a workspace write. Preparation
                // is pure: replay its guards in the same queue turn as rename/publication.
                var revalidated = self.store.state
                try mutate(&revalidated)
                Self.reconcileProjectAutomations(&revalidated, before: before)
                guard revalidated == candidate else { return false }
                // A write-ahead cancellation fence may run once here, never
                // during preparation or a conflicting retry. It must be safe
                // even if the following workspace rename fails.
                try willCommit()
                do { try self.store.commitLogicalProjects(candidate, version: version, staged: staged) }
                catch { throw SessionServerError.persistFailed(String(describing: error)) }
                self.stateDidCommit(before: before)
                didCommit(before)
                return true
            }
            if committed { return }
        }
        throw SessionServerError.persistFailed("Workspace kept changing while saving. Retry shortly.")
    }
}
