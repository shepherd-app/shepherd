import AppKit
import Foundation
import ShepherdCore
import ShepherdTestSupport
import Testing
@testable import ShepherdApp

@Suite("Choosing a space icon that can't be read", .mainActorExclusive)
@MainActor
struct SpaceIconErrorTests {
    @Test func theOldIconStaysAndOneSentenceSaysWhy() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let folder = app.dir.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let space = Fixture.space(path: folder.path)
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: []))
        try await eventuallyOnMain("the host to offer space icons") { vm.spaceIcon(host: nil) { $0.id == space.id } != nil }
        let target = try #require(vm.spaceIcon(host: nil) { $0.id == space.id }).target

        let context = try #require(CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        let image = NSBitmapImageRep(cgImage: try #require(context.makeImage()))
        let chosen = app.dir.appendingPathComponent("chosen.png")
        try #require(image.representation(using: .png, properties: [:])).write(to: chosen)
        await vm.setSpaceIcon(target, file: chosen)
        try await eventuallyOnMain("the chosen icon") { vm.spaceIcon(host: nil) { $0.id == space.id }?.facts.chosen == true }
        let before = try #require(vm.spaceIcon(host: nil) { $0.id == space.id }).facts

        await vm.setSpaceIcon(target, file: app.dir.appendingPathComponent("missing.png"))

        #expect(vm.actionError?.title == "Couldn’t set the icon")
        #expect(vm.actionError?.message == "“missing.png” couldn’t be read.")
        #expect(vm.spaceIcon(host: nil) { $0.id == space.id }?.facts == before)
    }
}
