import Foundation
import Testing
@testable import ShepherdSessions

struct PiUpstreamArchiveTests {
    private let end = Data(count: 1024)

    private func member(_ name: String, type: UInt8 = 48, value: String = "test") -> Data {
        var data = Data(count: 1024)
        func write(_ text: String, at start: Int) {
            data.replaceSubrange(start..<start + text.utf8.count, with: text.utf8)
        }
        write(name, at: 0)
        write(String(value.utf8.count, radix: 8), at: 124)
        data[156] = type
        write("ustar", at: 257)
        write(value, at: 512)
        return data
    }

    @Test func normalizesOnlyIdenticalDuplicates() throws {
        let plain = member("package/dist/file.js")
        let duplicate = member("package/./dist/file.js")
        let result = try PiUpstreamArchive.files(plain + duplicate + end)
        #expect(result == ["dist/file.js": Data("test".utf8)])
        #expect(throws: HarnessFailure.archive) {
            try PiUpstreamArchive.files(plain + member("package/./dist/file.js", value: "changed") + end)
        }
    }

    @Test func rejectsEscapesLinksAndUntrustedDependencies() {
        for path in ["/top/x", "top/../x", "top/x/../../escape", "top//x", "top/\\x", "top/x:y",
                     "top/\u{301}../x", "top/node_modules/extra/file", "top/Node_Modules/extra/file"] {
            #expect(throws: HarnessFailure.archive) { try PiUpstreamArchive.files(member(path) + end) }
        }
        for type: UInt8 in [49, 50, 51, 52, 54, 76] {
            #expect(throws: HarnessFailure.archive) { try PiUpstreamArchive.files(member("top/item", type: type) + end) }
        }
        let safe = member("package/file")
        for archive in [safe, safe + member("other/file") + end,
                        member("pax/meta", type: 120, value: "16 path=../evil\n") + safe + end] {
            #expect(throws: HarnessFailure.archive) { try PiUpstreamArchive.files(archive) }
        }
    }
}
