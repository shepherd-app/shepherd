import AppKit
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport
import Testing

@Suite(.integrationTimeLimit)
struct SidebarIconTests {
    private func drawing(_ color: String) -> Data {
        Data("<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 16 16\"><rect width=\"16\" height=\"16\" fill=\"\(color)\"/></svg>".utf8)
    }

    @Test func priorityReplacementAndUnsafeCandidates() throws {
        let scratch = try ScratchServer()
        defer { scratch.stop() }
        let root = scratch.dir.appendingPathComponent("checkout")
        let folder = root.appendingPathComponent(".shepherd")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let space = Space(name: "Ridge", path: root.path)
        let resolver = SidebarIconResolver()
        var time = ContinuousClock.now
        func read() -> Data? {
            defer { time = time.advanced(by: .seconds(15)) }
            return resolver.icons(for: [space], now: time)[space.id.rawValue]
        }
        #expect(read() == nil)
        let favicon = root.appendingPathComponent("favicon.svg")
        try drawing("blue").write(to: favicon)
        let blue = try #require(read())
        let svg = folder.appendingPathComponent("icon.svg"), png = folder.appendingPathComponent("icon.png")
        try drawing("red").write(to: svg)
        let red = try #require(read())
        #expect(red != blue)
        try blue.write(to: png)
        #expect(read() == blue)
        try Data(repeating: 0, count: 2 * 1024 * 1024 + 1).write(to: png)
        #expect(read() == red)
        try Data("bad".utf8).write(to: png)
        try drawing("tan").write(to: svg, options: .atomic)
        let tan = try #require(read())
        #expect(tan != blue && tan != red)
        try Data("<svg><path d='M0 0'/></svg>".utf8).write(to: svg)
        #expect(read() == blue)
        try drawing("tan").write(to: svg)
        let outside = scratch.dir.appendingPathComponent("outside")
        try FileManager.default.moveItem(at: folder, to: outside)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: outside)
        #expect(read() == blue)
        try FileManager.default.removeItem(at: favicon)
        try FileManager.default.createSymbolicLink(at: favicon, withDestinationURL: outside.appendingPathComponent("icon.svg"))
        #expect(read() == nil)
        // A link the user chose as the project folder is followed; only links inside it are not.
        let link = scratch.dir.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
        try FileManager.default.removeItem(at: favicon)
        try drawing("blue").write(to: favicon)
        let linked = Space(name: "Linked", path: link.path)
        #expect(SidebarIconResolver().icons(for: [linked])[linked.id.rawValue] == blue)
    }

    @Test func nestedAppIconAndIcoAreUsable() throws {
        let scratch = try ScratchServer()
        defer { scratch.stop() }
        let nested = scratch.dir.appendingPathComponent("src/app")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let space = Space(name: "Atlas", path: scratch.dir.path)
        try drawing("blue").write(to: nested.appendingPathComponent("icon.svg"))
        let resolver = SidebarIconResolver()
        let blue = try #require(resolver.icons(for: [space])[space.id.rawValue])
        let red = try #require(SidebarIconResolver.thumbnail(drawing("red"), path: "icon.svg"))
        // A one-entry ICO containing a PNG.
        var ico = Data([0, 0, 1, 0, 1, 0, 48, 48, 0, 0, 1, 0, 32, 0])
        withUnsafeBytes(of: UInt32(red.count).littleEndian) { ico.append(contentsOf: $0) }
        ico.append(contentsOf: [22, 0, 0, 0])
        ico.append(red)
        try ico.write(to: scratch.dir.appendingPathComponent("favicon.ico"))
        let preferred = try #require(resolver.icons(for: [space])[space.id.rawValue])
        #expect(preferred != blue)
    }

    /// A picture `width` wide and half as tall, all one color.
    private func picture(_ width: Int, red: Double) throws -> Data {
        let context = try #require(CGContext(data: nil, width: width, height: width / 2, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: red, green: 0, blue: 1 - red, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: width / 2))
        let image = try #require(context.makeImage())
        return try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
    }

    /// The middle pixel's color, by name: color spaces shift the exact values.
    private func middle(_ png: Data) throws -> String {
        let image = try #require(NSBitmapImageRep(data: png))
        let color = try #require(image.colorAt(x: image.pixelsWide / 2, y: image.pixelsHigh / 2)?.usingColorSpace(.deviceRGB))
        guard color.alphaComponent > 0.99 else { return "clear" }
        if color.redComponent > 0.8, color.greenComponent < 0.4, color.blueComponent < 0.4 { return "red" }
        if color.greenComponent > 0.8, color.redComponent < 0.4, color.blueComponent < 0.4 { return "green" }
        return "\(color)"
    }

    @Test func theSearchStopsAtItsLimitAndNeverLooksThroughTheHomeFolder() throws {
        let folder = try makeScratchDirectory("many-folders")
        defer { try? FileManager.default.removeItem(at: folder) }
        for index in 0..<450 {
            let set = folder.appending(path: "Media.xcassets/A\(String(format: "%03d", index)).appiconset")
            try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
            if index == 449 { try Data([1]).write(to: set.appending(path: "icon.png")) }
        }
        let root = open(folder.path, O_DIRECTORY | O_RDONLY)
        defer { close(root) }
        #expect(AppIconSearch.paths(in: root).isEmpty, "an asset catalog counts toward the limit")
        #expect(SidebarIconResolver.searches(folder.resolvingSymlinksInPath().path))
        for path in ["/", "/Users", FileManager.default.homeDirectoryForCurrentUser.path] { #expect(!SidebarIconResolver.searches(path)) }
    }

    @Test func aLayeredIconFollowsItsImages() throws {
        let folder = try makeScratchDirectory("layer-edit")
        defer { try? FileManager.default.removeItem(at: folder) }
        let icon = folder.appending(path: "AppIcon.icon")
        try FileManager.default.createDirectory(at: icon.appending(path: "Assets"), withIntermediateDirectories: true)
        try Data(#"{"groups":[{"layers":[{"image-name":"mark.svg","name":"mark"}]}]}"#.utf8).write(to: icon.appending(path: "icon.json"))
        func draw(_ color: String) throws {
            try Data("<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 1024 1024'><rect x='0' y='0' width='1024' height='1024' fill='\(color)'/></svg>".utf8)
                .write(to: icon.appending(path: "Assets/mark.svg"))
        }
        let space = Space(name: "acme-web", path: folder.path), resolver = SidebarIconResolver(), start = ContinuousClock.now
        #expect(resolver.icons(for: [space], now: start).isEmpty, "its image isn't there yet")
        try draw("#ff0000")
        let red = try middle(try #require(resolver.icons(for: [space], now: start.advanced(by: .seconds(130)))[space.id.rawValue]))
        try draw("#00ff00")
        let green = try middle(try #require(resolver.icons(for: [space], now: start.advanced(by: .seconds(260)))[space.id.rawValue]))
        #expect([red, green] == ["red", "green"])
    }

    /// Shepherd's own icons: gradients per appearance, and a drawing placed by a list of transforms.
    @Test(arguments: ["AppIcon", "AppIconNightly"])
    func drawsARealAppIcon(name: String) throws {
        let source = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../App/\(name).icon").standardizedFileURL
        let folder = try makeScratchDirectory("real-icon")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder.appending(path: "App"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: source, to: folder.appending(path: "App/\(name).icon"))
        let space = Space(name: "acme-web", path: folder.path)
        let png = try #require(SidebarIconResolver().icons(for: [space])[space.id.rawValue])
        let image = try #require(NSBitmapImageRep(data: png))
        let colors = Set((0..<image.pixelsWide).compactMap { image.colorAt(x: $0, y: image.pixelsHigh / 2)?.usingColorSpace(.deviceRGB) }
            .filter { $0.alphaComponent > 0.99 }.map { Int($0.brightnessComponent * 4) })
        #expect(colors.count > 1, "the drawing shows on its background")
    }

    @Test func findsAnXcodeAppsIconAndPrefersTheLayeredOne() throws {
        let scratch = try ScratchServer()
        defer { scratch.stop() }
        let root = scratch.dir.appendingPathComponent("player")
        let set = root.appendingPathComponent("Player/Assets.xcassets/AppIcon.appiconset")
        try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
        let space = Space(name: "Player", path: root.path), resolver = SidebarIconResolver()
        func read() throws -> Data {
            resolver.recheck()
            return try #require(resolver.icons(for: [space])[space.id.rawValue])
        }
        try picture(16, red: 0).write(to: set.appendingPathComponent("icon-16.png"))
        try picture(1024, red: 1).write(to: set.appendingPathComponent("icon-1024.png"))
        try picture(2048, red: 0).write(to: set.appendingPathComponent("icon-dark.png"))
        let largest = try middle(read())
        #expect(largest == "red", "the largest image that isn't drawn for dark")
        // node_modules is never an answer, however good its icon.
        let vendored = root.appendingPathComponent("node_modules/kit/AppIcon.icon")
        try FileManager.default.createDirectory(at: vendored, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: vendored.appendingPathComponent("icon.json"))
        let kept = try middle(read())
        #expect(kept == "red")

        let layered = root.appendingPathComponent("Player/AppIcon.icon")
        try FileManager.default.createDirectory(at: layered.appendingPathComponent("Assets"), withIntermediateDirectories: true)
        try Data("""
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024"><g transform="translate(256 256)"><g transform="scale(2)">
        <rect width="256" height="256" fill="black"/></g></g></svg>
        """.utf8).write(to: layered.appendingPathComponent("Assets/mark.svg"))
        try Data("""
        {"fill": {"solid": "srgb:1,1,1,1"}, "groups": [{"layers": [{"image-name": "mark.svg", "fill-specializations": [
          {"value": {"solid": "srgb:0,1,0,1"}}, {"appearance": "dark", "value": {"solid": "srgb:1,0,0,1"}}]}]}]}
        """.utf8).write(to: layered.appendingPathComponent("icon.json"))
        let png = try read()
        let drawn = try middle(png)
        #expect(drawn == "green", "the layer in its default fill")
        let image = try #require(NSBitmapImageRep(data: png))
        let edge = try #require(image.colorAt(x: 2, y: image.pixelsHigh / 2)?.usingColorSpace(.deviceRGB))
        let white = edge.redComponent > 0.99 && edge.greenComponent > 0.99 && edge.blueComponent > 0.99
        #expect(white, "on the icon's own background")
        #expect(image.colorAt(x: 0, y: 0)?.alphaComponent == 0, "with an app icon's rounded corners")
        #expect(resolver.chosen.isEmpty)
    }

    @Test func aDeviceChoosesASpacesIconAndGoesBackToTheProjectsOwn() async throws {
        let remote = try RemoteHost()
        defer { remote.stop() }
        let root = remote.host.dir.appendingPathComponent("ridge")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try drawing("green").write(to: root.appendingPathComponent("favicon.svg"))
        let space = Space(name: "Ridge", path: root.path)
        try await remote.host.seed(Fixture.workspace([Fixture.agent(in: space, name: "Maps")], space: space))
        let client = try await remote.typed()
        defer { client.disconnect() }
        let states = Locked<[ShepherdState]>([])
        client.onStateChanged = { state in states.withValue { $0.append(state) } }

        let wide = try picture(1200, red: 1)
        let saved = try #require(SpaceIconImage.png(wide))
        let size = try #require(NSBitmapImageRep(data: saved))
        #expect(size.pixelsWide == SpaceIconImage.pixels && size.pixelsHigh == SpaceIconImage.pixels, "whole, on a square")
        try await client.setSpaceIcon(saved, spaceID: space.id)
        let file = root.appendingPathComponent(".shepherd/icon.png")
        #expect(try Data(contentsOf: file) == saved)
        try await eventually("every client sees the chosen icon") {
            guard let state = states.current.last, let icon = state.sidebarIcons?[space.id.rawValue] else { return false }
            return state.chosenSpaceIcons == [space.id.rawValue] && (try? middle(icon)) == "red"
        }
        #expect(states.current.last?.persisted.chosenSpaceIcons == nil)
        let files = try FileManager.default.contentsOfDirectory(atPath: root.path + "/.shepherd")
        #expect(files == ["icon.png"], "no temporary file stays")

        // A refused picture leaves the chosen one.
        await #expect(throws: RemoteHostClientError.self) { try await client.setSpaceIcon(Data("words".utf8), spaceID: space.id) }
        #expect(try Data(contentsOf: file) == saved)

        try await client.setSpaceIcon(nil, spaceID: space.id)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(FileManager.default.fileExists(atPath: root.path + "/favicon.svg"))
        try await eventually("the project's own icon is back") {
            guard let state = states.current.last, let icon = state.sidebarIcons?[space.id.rawValue] else { return false }
            return state.chosenSpaceIcons == nil && (try? middle(icon)) != "red"
        }

        // A link in the way is never written through or removed.
        let outside = remote.host.dir.appendingPathComponent("outside.png")
        try Data("keep".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: outside)
        await #expect(throws: RemoteHostClientError.self) { try await client.setSpaceIcon(saved, spaceID: space.id) }
        await #expect(throws: RemoteHostClientError.self) { try await client.setSpaceIcon(nil, spaceID: space.id) }
        #expect(try String(contentsOf: outside, encoding: .utf8) == "keep")
    }

    @Test func pairedFrameLimitDoesNotStripTheLocalAppsIcon() async throws {
        let remote = try RemoteHost()
        defer { remote.stop() }
        let space = Space(name: "Ridge", path: remote.host.dir.path)
        try drawing("red").write(to: remote.host.dir.appendingPathComponent("favicon.svg"))
        let device = try await remote.raw()
        let socket = remote.host.dir.appendingPathComponent("local.sock").path
        try remote.server.startLocalListener(path: socket, tokenURL: remote.host.dir.appendingPathComponent("remote-token"))
        let app = RemoteHostClient(localSocket: socket)
        defer { app.disconnect() }
        let updates = Locked<[ShepherdState]>([])
        app.onStateChanged = { state in updates.withValue { $0.append(state) } }
        _ = try await app.connect(host: "", port: 0, token: remote.token, clientName: "Shepherd",
                                  capabilities: [RemoteProtocol.localThreadsCapability])
        var full = Fixture.workspace([Fixture.agent(in: space, name: "Map")], space: space)
        let size = try NDJSON.encode(RemoteReply.stateChanged(state: full)).count
        full.agents[0].name += String(repeating: "x", count: NDJSON.maxPayloadBytes - size - 128)
        try await remote.host.seed(full)
        _ = try await device.frames { reply in
            if case .stateChanged(let state) = reply { return state.agents.first?.name == full.agents.first?.name }
            return false
        }
        try await eventually("the local frame retains its thumbnail") { updates.current.last?.sidebarIcons?[space.id.rawValue] != nil }
        try device.send(.stateFetch(id: 10))
        let frames = try await device.frames { if case .state(10, _) = $0 { return true }; return false }
        guard case .state(_, let paired) = frames.last else { Issue.record("Missing paired state"); return }
        #expect(paired.sidebarIcons == nil)
        #expect(paired.agents.count == 1)
    }

    @Test func ownerPushesIconAndRemovalAndReconnectGetsCurrentIcon() async throws {
        let remote = try RemoteHost()
        defer { remote.stop() }
        let space = Space(name: "Ridge", path: remote.host.dir.path)
        let file = remote.host.dir.appendingPathComponent("favicon.svg")
        try await remote.host.seed(Fixture.workspace([Fixture.agent(in: space, name: "Maps")], space: space))
        let device = try await remote.raw()
        try device.send(.stateFetch(id: 1))
        _ = try await device.frames { if case .state(1, _) = $0 { return true }; return false }
        try drawing("green").write(to: file)
        let frames = try await device.frames(until: { frame in
            if case .stateChanged(let state) = frame { return state.sidebarIcons?[space.id.rawValue] != nil }
            return false
        }, timeout: .seconds(25))
        guard case .stateChanged(let pushed) = frames.last else { Issue.record("Missing icon update"); return }
        #expect(pushed.persisted.sidebarIcons == nil)
        let socket = remote.host.dir.appendingPathComponent("local.sock").path
        try remote.server.startLocalListener(path: socket, tokenURL: remote.host.dir.appendingPathComponent("remote-token"))
        let app = RemoteHostClient(localSocket: socket)
        defer { app.disconnect() }
        let snapshot = try await app.connect(host: "", port: 0, token: remote.token, clientName: "Shepherd",
                                             capabilities: [RemoteProtocol.localThreadsCapability])
        #expect(snapshot.sidebarIcons == pushed.sidebarIcons)
        let received = Locked<[ShepherdState]>([])
        app.onStateChanged = { update in received.withValue { $0.append(update) } }
        // Renaming the space too: its folder is the same, so its icon stays (the same revision below).
        var title = space
        title.name = "Ridge Maps"
        let renamed = Fixture.workspace([Fixture.agent(in: title, name: "Updated")], space: title)
        try await remote.host.seed(renamed)
        try await eventually("a later update retains the logo") {
            received.current.last?.agents.first?.name == "Updated" && received.current.last?.sidebarIcons == pushed.sidebarIcons
        }
        _ = try await device.frames { frame in
            if case .stateChanged(let state) = frame {
                return state.sidebarIcons == nil && state.sidebarIconRevision == pushed.sidebarIconRevision
            }
            return false
        }
        try FileManager.default.removeItem(at: file)
        _ = try await device.frames { frame in
            if case .stateChanged(let state) = frame { return state.sidebarIcons == nil && state.sidebarIconRevision == nil }
            return false
        }
        try await eventually("the Mac drops a removed logo") { received.current.last?.sidebarIcons == nil }
    }
}
