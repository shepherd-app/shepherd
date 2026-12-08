import Darwin
import Foundation
import Testing
@testable import ShepherdProtocol

/// A message decodes on whatever thread read it: a dispatch worker, a secondary `Thread` or a Swift Testing thread has 512 KiB
/// of stack. In a debug build an `init(from:)` that assigns `self = .case(...)` reserves a temporary of the whole enum for every
/// arm, so while `RemoteRequest` and `RemoteReply` did, one request took over 200 KiB to decode, and a `fleetPeerAnswer` (a
/// reply inside a request) about 450 KiB, which crashed the protocol tests on CI's compiler.
@Suite("Wire stack")
struct WireStackTests {
    /// A quarter of a secondary thread's stack, so a decode never decides whether the caller's own frames still fit.
    static let budget = 128 << 10

    @Test func aRemoteMessageDecodesInAQuarterOfAThreadStack() throws {
        for request in RemoteRequestTests.wireSamples {
            let line = try NDJSON.encode(request).dropLast()
            let used = Self.stackBytes { _ = try? NDJSON.decode(RemoteRequest.self, from: line) }
            #expect(used < Self.budget, "RemoteRequest.\(Wire.caseName(request)) took \(used >> 10) KiB of stack to decode")
        }
        for reply in RemoteReplyTests.wireSamples {
            let line = try NDJSON.encode(reply).dropLast()
            let used = Self.stackBytes { _ = try? NDJSON.decode(RemoteReply.self, from: line) }
            #expect(used < Self.budget, "RemoteReply.\(Wire.caseName(reply)) took \(used >> 10) KiB of stack to decode")
        }
    }

    /// The server decodes these on its queue, a dispatch worker. (Only the extensions read `ExtensionReply`.)
    @Test func anExtensionMessageDecodesInAQuarterOfAThreadStack() throws {
        for message in ExtensionMessageTests.samples {
            let line = try NDJSON.encode(message).dropLast()
            let used = Self.stackBytes { _ = try? NDJSON.decode(ExtensionMessage.self, from: line) }
            #expect(used < Self.budget, "ExtensionMessage.\(Wire.caseName(message)) took \(used >> 10) KiB of stack to decode")
        }
    }

    /// Runs `body` on a thread whose 1 MiB stack starts filled with a pattern, and returns how many bytes of it `body` wrote.
    static func stackBytes(_ body: @escaping () -> Void) -> Int {
        let size = 1 << 20
        guard let stack = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0), stack != MAP_FAILED else { return .max }
        defer { munmap(stack, size) }
        memset(stack, 0xA5, size)
        var attributes = pthread_attr_t()
        pthread_attr_init(&attributes)
        defer { pthread_attr_destroy(&attributes) }
        pthread_attr_setstack(&attributes, stack, size)
        let box = Unmanaged.passRetained(Body(body))
        var thread: pthread_t?
        guard pthread_create(&thread, &attributes, { context in
            Unmanaged<Body>.fromOpaque(context).takeRetainedValue().run()
            return nil
        }, box.toOpaque()) == 0, let thread else {
            box.release()
            return .max
        }
        pthread_join(thread, nil)
        // The stack grows down: the lowest byte that lost the pattern is the deepest the thread went.
        let bytes = stack.assumingMemoryBound(to: UInt8.self)
        var untouched = 0
        while untouched < size, bytes[untouched] == 0xA5 { untouched += 1 }
        return size - untouched
    }

    private final class Body: @unchecked Sendable {
        let run: () -> Void
        init(_ run: @escaping () -> Void) { self.run = run }
    }
}

