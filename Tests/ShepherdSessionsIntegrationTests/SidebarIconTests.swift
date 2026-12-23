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
