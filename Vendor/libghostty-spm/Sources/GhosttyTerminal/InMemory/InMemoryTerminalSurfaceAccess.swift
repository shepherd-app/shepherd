import Foundation
import GhosttyKit

/// Serializes host output while keeping the raw surface alive for each C call: a surface is freed
/// through `retire`, after the calls using it return, and no thread ever waits for them.
final class InMemoryTerminalSurfaceAccess: @unchecked Sendable {
    typealias Write = @Sendable (ghostty_surface_t, Data) -> Void
    typealias ProcessExit = @Sendable (ghostty_surface_t, UInt32, UInt64) -> Void

    private let condition = NSCondition()
    private let outputQueue = DispatchQueue(
        label: "com.lakr233.libghostty-spm.in-memory-output",
        qos: .userInitiated
    )
    private let write: Write
    private let processExit: ProcessExit

    private var surface: ghostty_surface_t?
    /// Invalidates work that was enqueued for a surface that has been replaced.
    private var generation: UInt64 = 0
    /// C operations running on each surface now. A surface is freed only through `retire`, which
    /// waits for its count to reach zero without ever blocking the caller: an operation can itself
    /// be waiting on the main thread (a full app mailbox, which only a main-thread tick drains), so
    /// a main-thread teardown that waited for it would be a deadlock.
    private var activeOperations: [ghostty_surface_t: Int] = [:]
    /// What to run on the main thread once a surface has no operation left.
    private var retirements: [ghostty_surface_t: [@MainActor () -> Void]] = [:]
    /// Bytes received while no surface is attached, replayed into the next
    /// one. The host's transport does not pause while a view (re)builds its
    /// surface — a reattach replay that lands in that gap used to be dropped
    /// wholesale, leaving the restored session showing only whatever the
    /// shell printed afterwards. Bounded: oldest bytes go first, matching
    /// what a terminal scrollback would have forgotten anyway.
    private var pendingWrites = Data()
    private static let pendingWriteByteLimit = 1 << 20
    /// The most bytes one parser call takes. The slices of a burst that a replacement invalidated
    /// are retired unapplied, so a retiring surface is held for one slice, never a whole burst.
    /// Slices are consecutive on the one serial queue, so the byte stream the parser sees is unchanged.
    static let writeSliceBytes = 32 * 1024

    init(
        write: @escaping Write,
        processExit: @escaping ProcessExit
    ) {
        self.write = write
        self.processExit = processExit
    }

    func setSurface(_ surface: ghostty_surface_t?) {
        condition.lock()
        generation &+= 1
        self.surface = surface
        // Flush bytes that arrived surfaceless, ahead of anything received
        // after this call: both ride the same serial queue, so enqueueing
        // here (before the lock drops for good) preserves stream order.
        var flush: Data?
        if surface != nil, !pendingWrites.isEmpty {
            flush = pendingWrites
            pendingWrites = Data()
        }
        let flushGeneration = generation
        condition.unlock()
        if let flush {
            outputQueue.async { [self] in
                writeSliced(flush, generation: flushGeneration)
            }
        }
    }

    @discardableResult
    func clearSurface(ifMatches expectedSurface: ghostty_surface_t?) -> Bool {
        condition.lock()
        guard surface == expectedSurface else {
            condition.unlock()
            return false
        }

        generation &+= 1
        surface = nil
        condition.unlock()
        return true
    }

    /// Runs `release` (which frees `surface` and what its callbacks use) on the main thread once no
    /// operation uses `surface`: now, if none does, otherwise when the last one returns. Never
    /// waits, so the main thread keeps running whatever an operation in flight is waiting for.
    /// Call it after the surface was cleared or replaced, so no new operation starts on it.
    /// Returns whether `release` ran already (false: an operation holds the surface).
    @MainActor
    @discardableResult
    func retire(_ retiring: ghostty_surface_t, release: @escaping @MainActor () -> Void) -> Bool {
        condition.lock()
        guard activeOperations[retiring] != nil else {
            condition.unlock()
            release()
            return true
        }
        retirements[retiring, default: []].append(release)
        condition.unlock()
        return false
    }

    var currentSurface: ghostty_surface_t? {
        condition.lock()
        defer { condition.unlock() }
        return surface
    }

    @discardableResult
    func enqueueWrite(_ data: Data, completion: (@Sendable () -> Void)? = nil) -> Bool {
        condition.lock()
        guard surface != nil else {
            pendingWrites.append(data)
            let excess = pendingWrites.count - Self.pendingWriteByteLimit
            if excess > 0 {
                pendingWrites.removeFirst(excess)
            }
            condition.unlock()
            completion?()
            return true
        }
        let writeGeneration = generation
        condition.unlock()
        outputQueue.async { [self] in
            // Retirement is acknowledged even when replacement invalidates this write.
            defer { completion?() }
            writeSliced(data, generation: writeGeneration)
        }
        return true
    }

    @discardableResult
    func enqueueSurfaceOperation(
        _ operation: @escaping @Sendable (ghostty_surface_t) -> Void
    ) -> Bool {
        guard let generation = currentGeneration else { return false }
        outputQueue.async { [self] in
            withSurface(generation: generation, operation)
        }
        return true
    }

    @discardableResult
    func enqueueProcessExit(
        exitCode: UInt32,
        runtimeMilliseconds: UInt64
    ) -> Bool {
        guard let generation = currentGeneration else { return false }
        outputQueue.async { [self] in
            withSurface(generation: generation) { surface in
                processExit(surface, exitCode, runtimeMilliseconds)
            }
        }
        return true
    }

    func withCurrentSurface<Result>(
        _ operation: (ghostty_surface_t) -> Result
    ) -> Result? {
        condition.lock()
        guard let surface else {
            condition.unlock()
            return nil
        }
        activeOperations[surface, default: 0] += 1
        condition.unlock()

        defer { finishOperation(surface) }
        return operation(surface)
    }

    func waitForPendingOutput() {
        outputQueue.sync {}
    }

    private var currentGeneration: UInt64? {
        condition.lock()
        defer { condition.unlock() }
        return surface == nil ? nil : generation
    }

    /// Hands `data` to the parser one slice at a time; the rest of a write whose surface was
    /// replaced or cleared is not applied to its replacement. Output queue.
    private func writeSliced(_ data: Data, generation expectedGeneration: UInt64) {
        var offset = data.startIndex
        while offset < data.endIndex {
            let end = data.index(offset, offsetBy: Self.writeSliceBytes, limitedBy: data.endIndex) ?? data.endIndex
            let slice = data.subdata(in: offset..<end)
            guard withSurface(generation: expectedGeneration, { surface in write(surface, slice) }) else { return }
            offset = end
        }
    }

    /// Runs `operation` on the surface if it is still the one of `expectedGeneration`; false when
    /// it was replaced or cleared and nothing ran.
    @discardableResult
    private func withSurface(
        generation expectedGeneration: UInt64,
        _ operation: (ghostty_surface_t) -> Void
    ) -> Bool {
        condition.lock()
        guard generation == expectedGeneration, let surface else {
            condition.unlock()
            return false
        }
        activeOperations[surface, default: 0] += 1
        condition.unlock()

        defer { finishOperation(surface) }
        operation(surface)
        return true
    }

    private func finishOperation(_ surface: ghostty_surface_t) {
        condition.lock()
        let remaining = (activeOperations[surface] ?? 1) - 1
        var due: [@MainActor () -> Void] = []
        if remaining > 0 {
            activeOperations[surface] = remaining
        } else {
            activeOperations.removeValue(forKey: surface)
            due = retirements.removeValue(forKey: surface) ?? []
        }
        condition.unlock()
        guard !due.isEmpty else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated { for release in due { release() } }
        }
    }
}
