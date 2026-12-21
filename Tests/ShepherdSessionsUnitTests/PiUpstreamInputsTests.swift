import CryptoKit
import Foundation
import Testing
@testable import ShepherdSessions

struct PiUpstreamInputsTests {
    private func resource(_ name: String) throws -> Data {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return try Data(contentsOf: root.appendingPathComponent("scripts/" + name))
    }

    private func inputs(_ edit: (inout [String: Any]) throws -> Void = { _ in }) throws -> PiUpstreamInputs {
        let data = try resource("pi-engine-pin.json")
        var pin = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        try edit(&pin)
        return try PiUpstreamInputs(builtInPin: JSONSerialization.data(withJSONObject: pin),
                                    lock: resource("pi-engine-lock/package-lock.json"))
    }

    @Test func checkedInPinResolvesOnlyOfficialArchives() throws {
        let sources = try inputs()
        #expect(sources.node.url.host == "nodejs.org")
        #expect(sources.pi.url.lastPathComponent == "pi-coding-agent-\(sources.version).tgz")
        #expect(sources.modules.keys.contains { $0.contains("/node_modules/") })
        for item in [sources.pi] + sources.modules.values {
            #expect(item.url.scheme == "https")
            #expect(item.url.host == "registry.npmjs.org")
        }
    }

    @Test func stockAcquisitionNeedsNoShepherdPatchesOrRebuild() throws {
        let sources = try inputs { pin in
            pin.removeValue(forKey: "patch")
            pin.removeValue(forKey: "bundler")
        }
        #expect(sources.modules["esbuild-wasm"] == nil)
        #expect(throws: PiUpstreamInputs.Failure.digest) {
            try sources.pi.verify(Data("migrated runtime \(sources.version)".utf8))
        }
    }

    @Test func rejectsWrongOriginMissingModulesAndMismatchedLock() throws {
        #expect(throws: PiUpstreamInputs.Failure.incompatibleResources) {
            try inputs { pin in
                var pi = try #require(pin["pi"] as? [String: String])
                pi["tarball"] = pi["tarball"]?.replacingOccurrences(of: "npmjs.org", with: "npmjs.org.example")
                pin["pi"] = pi
            }
        }
        #expect(throws: PiUpstreamInputs.Failure.incompatibleResources) {
            try inputs { pin in
                var modules = try #require(pin["modules"] as? [String: Any])
                modules.removeValue(forKey: "jiti")
                pin["modules"] = modules
            }
        }
        #expect(throws: PiUpstreamInputs.Failure.incompatibleResources) {
            try inputs { pin in
                var lock = try #require(pin["lock"] as? [String: String])
                lock["sha256"] = String(repeating: "0", count: 64)
                pin["lock"] = lock
            }
        }
    }

    @Test func rejectsTraversalInAnOtherwiseWellFormedModulePin() throws {
        #expect(throws: PiUpstreamInputs.Failure.invalidPin) {
            try inputs { pin in
                var modules = try #require(pin["modules"] as? [String: Any])
                modules["../node_modules/jiti"] = modules.removeValue(forKey: "jiti")
                pin["modules"] = modules
            }
        }
    }

    @Test func verifiesNodeHexAndNpmIntegrityBeforeExtraction() throws {
        let bytes = Data("fixture".utf8)
        let sources = try inputs { pin in
            var node = try #require(pin["node"] as? [String: Any])
            var archives = try #require(node["archives"] as? [String: [String: String]])
            archives["arm64"]?["sha256"] = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            node["archives"] = archives
            pin["node"] = node
            var pi = try #require(pin["pi"] as? [String: String])
            pi["integrity"] = "sha512-" + Data(SHA512.hash(data: bytes)).base64EncodedString()
            pin["pi"] = pi
        }
        for item in [sources.node, sources.pi] {
            try item.verify(bytes)
            #expect(throws: PiUpstreamInputs.Failure.digest) { try item.verify(bytes + Data([0])) }
        }
    }
}
