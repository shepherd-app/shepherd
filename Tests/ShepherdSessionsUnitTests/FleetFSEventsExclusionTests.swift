import Foundation
import Testing
@testable import ShepherdSessions

/// Which events the stream keeps: build folders out, everything else (the root itself, outside paths,
/// names that merely contain a build folder's name) in.
@Suite("Fleet FSEvents exclusions")
struct FleetFSEventsExclusionTests {
    private let root = "/repo"
    private func excluded(_ path: String) -> Bool {
        FleetFSEvents.isExcluded(path, root: root, names: FleetFSEvents.excludedDirectoryNames)
    }

    @Test func buildFoldersAreExcludedAtAnyDepth() {
        #expect(excluded("/repo/.build/debug/app"))
        #expect(excluded("/repo/.build"))
        #expect(excluded("/repo/packages/web/node_modules/react/index.js"))
        #expect(excluded("/repo/ios/DerivedData/Build/Products/app"))
        #expect(excluded("/repo/target/debug/app"))
    }

    @Test func everythingElseIsKept() {
        #expect(!excluded("/repo"))
        #expect(!excluded("/repo/.git/index"))
        #expect(!excluded("/repo/src/app.ts"))
        #expect(!excluded("/repo/src/builder.ts"))
        #expect(!excluded("/repo/src/build-tools/run.sh"))
        #expect(!excluded("/repo/build.gradle"))
        #expect(!excluded("/other/.build/debug/app"))
        #expect(!excluded("/repo2/.build/debug/app"))
    }
}
