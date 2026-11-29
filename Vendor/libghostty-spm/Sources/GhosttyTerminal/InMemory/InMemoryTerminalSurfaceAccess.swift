import Foundation
import GhosttyKit

/// Serializes host output while keeping the raw surface alive for each C call.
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
    /// Prevents the caller from freeing a surface while a C operation uses it.
    private var activeOperations = 0
    /// Bytes received while no surface is attached, replayed into the next
    /// one. The host's transport does not pause while a view (re)builds its
    /// surface — a reattach replay that lands in that gap used to be dropped
    /// wholesale, leaving the restored session showing only whatever the
    /// shell printed afterwards. Bounded: oldest bytes go first, matching
    /// what a terminal scrollback would have forgotten anyway.
    private var pendingWrites = Data()
    private static let pendingWriteByteLimit = 1 << 20
    /// The most bytes one parser call takes. Replacing or clearing a surface (the main thread)
    /// waits for the call in flight, so it waits for at most one slice, never a whole burst; the
    /// slices of a burst that the replacement invalidated are retired unapplied. Slices are
    /// consecutive on the one serial queue, so the byte stream the parser sees is unchanged.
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
        self.surface = nil
        waitForActiveOperations()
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
        waitForActiveOperations()
        condition.unlock()
        return true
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
        activeOperations += 1
        condition.unlock()

        defer { finishOperation() }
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

    /// Hands `data` to the parser one slice at a time. The lock is free between slices: a waiting
    /// teardown proceeds, and the rest of the write, now for a surface that is gone, is not applied
    /// to its replacement. Output queue.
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
        activeOperations += 1
        condition.unlock()

        defer { finishOperation() }
        operation(surface)
        return true
    }

    private func finishOperation() {
        condition.lock()
        activeOperations -= 1
        if activeOperations == 0 {
            condition.broadcast()
        }
        condition.unlock()
    }

    private func waitForActiveOperations() {
        while activeOperations > 0 {
            condition.wait()
        }
    }
}
