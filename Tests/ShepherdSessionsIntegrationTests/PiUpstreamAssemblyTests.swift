import Foundation
import ShepherdTestSupport
import Testing
@testable import ShepherdSessions

@Suite(.integrationTimeLimit)
struct PiUpstreamAssemblyTests {
    private func inputs() throws -> PiUpstreamInputs {
        let scripts = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("scripts")
        return try PiUpstreamInputs(builtInPin: Data(contentsOf: scripts.appendingPathComponent("pi-engine-pin.json")),
                                    lock: Data(contentsOf: scripts.appendingPathComponent("pi-engine-lock/package-lock.json")))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["SHEPHERD_PI_UPSTREAM_CACHE"] != nil,
                   "set SHEPHERD_PI_UPSTREAM_CACHE to pi_engine.py's offline cache"))
    func assemblesStockSDKFromVerifiedUpstreamArchives() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["SHEPHERD_PI_UPSTREAM_CACHE"])
        let downloads = URL(fileURLWithPath: path).appendingPathComponent("downloads")
        let sources = try inputs()
        let tree = try makeScratchDirectory("pi-upstream")
        defer { try? FileManager.default.removeItem(at: tree) }
        try await sources.stage(into: tree) { url, limit in
            let name: String
            if url == sources.node.url {
                name = url.lastPathComponent
            } else {
                let key = url == sources.pi.url ? "pi" : sources.modules.first { $0.value.url == url }?.key
                guard let key else { throw HarnessFailure.endpoint }
                name = key.replacingOccurrences(of: "/", with: "__") + "-" + url.lastPathComponent
            }
            let bytes = try Data(contentsOf: downloads.appendingPathComponent(name))
            guard bytes.count <= limit else { throw HarnessFailure.download }
            return bytes
        }
        let node = tree.appendingPathComponent("Helpers/node")
        #expect(FileManager.default.isExecutableFile(atPath: node.path))
        let engine = tree.appendingPathComponent("Resources/pi-engine")
        let nested = try #require(sources.modules.keys.first { $0.contains("/node_modules/") })
        for name in ["dist/bundle/cli.js", "dist/index.js", "dist/cli.js", "node_modules/\(nested)/package.json",
                     "node_modules/quickjs-wasi/quickjs.wasm", "LICENSE", "NODE-LICENSE", "THIRD-PARTY-NOTICES"] {
            #expect(FileManager.default.fileExists(atPath: engine.appendingPathComponent(name).path))
        }
        #expect(!FileManager.default.fileExists(atPath: engine.appendingPathComponent("node_modules/.bin").path))
    }

    @Test func refusesCorruptNodeBeforeExtraction() async throws {
        let sources = try inputs()
        let tree = try makeScratchDirectory("pi-upstream-corrupt")
        defer { try? FileManager.default.removeItem(at: tree) }
        await #expect(throws: PiUpstreamInputs.Failure.digest) {
            try await sources.stage(into: tree) { _, _ in Data("not Node".utf8) }
        }
        #expect(!FileManager.default.fileExists(atPath: tree.appendingPathComponent("Helpers/node").path))
    }
}
