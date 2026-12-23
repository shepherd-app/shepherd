import CoreGraphics
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdSessions
import ShepherdTestSupport
import Testing
@testable import ShepherdApp

/// Add to draft (`ShepherdViewModel.addCaptureToDraft`): a draft holds one capture.
@Suite("Screen capture draft", .mainActorExclusive)
@MainActor
struct CaptureDraftTests {
    private static func capture(_ id: String) throws -> CaptureResult {
        let context = try #require(CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let picture = try #require(context.makeImage())
        let manifest = CaptureManifest(id: id, createdAt: Date(timeIntervalSince1970: 0), duration: 14, target: .init(app: "Browser"),
                                       frames: [], strokes: [], pins: [])
        return CaptureResult(id: id, folder: URL(fileURLWithPath: "/tmp/\(id).capture"), manifest: manifest, thumbnails: [],
                             sheetImage: picture, images: [NativeImage(mimeType: "image/png", data: Data(id.utf8), name: "sheet.png")],
                             commands: nil, poster: picture)
    }

    @Test func aSecondCaptureIsRefusedAndTheFirstStays() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let space = Fixture.space(path: app.dir.path)
        let agent = Fixture.agent(in: space)
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: [agent]))
        let id = agent.agent.id

        // The first capture is put there as Add to draft leaves it, without bringing Shepherd forward (a test never takes focus).
        let first = CaptureDraft(try Self.capture("before"))
        vm.threadStores.input(for: id).capture = first
        vm.threadStores.store(for: id).draft = "Before."
        let refused = await #expect(throws: AgentStartFailure.self) {
            _ = try await vm.addCaptureToDraft(Self.capture("after"), note: "After.", to: .thread(id))
        }
        #expect(refused?.message == "That thread's draft already has a capture. Send or remove it first.")
        #expect(vm.threadStores.input(for: id).capture?.id == first.id)
        #expect(vm.threadStores.store(for: id).draft == "Before.")
    }
}
