import Foundation
import ShepherdCore
import Testing
@testable import ShepherdSessions

struct MuseChildTests {
    private func plan(tools: [String]) -> ChildLauncher.Run {
        .init(id: "native-example", dir: URL(fileURLWithPath: "/fixture/native-example"), cwd: "/fixture",
              engine: .muse, model: "meta/example", thinking: "low", tools: tools,
              systemPromptMode: "append", inheritProjectContext: true, skills: [], extensions: [],
              attempt: nil, seed: nil, ownedThread: nil)
    }

    @Test func builtInProfilesUseTheMatchingMusePermissionMode() throws {
        for (name, profile) in ChildProfiles.bundled {
            let run = plan(tools: profile.tools)
            let readOnly = try ChildLauncher.museReadOnly(run)
            #expect(readOnly == (name != "worker"))
        }
    }

    @Test func unsupportedRestrictionsNeverBecomeFullAccess() {
        for tools in [[], ["read"], ["read", "grep", "find", "ls", "bash"], ChildProfiles.workerTools + ["design_read"]] {
            #expect(throws: ChildLauncher.Unavailable.self) { try ChildLauncher.museReadOnly(plan(tools: tools)) }
        }
        var run = plan(tools: ChildProfiles.workerTools)
        run.inheritProjectContext = false
        #expect(throws: ChildLauncher.Unavailable.self) { try ChildLauncher.museReadOnly(run) }
        run.inheritProjectContext = true
        run.extensions = ["custom.ts"]
        #expect(throws: ChildLauncher.Unavailable.self) { try ChildLauncher.museReadOnly(run) }
    }

    @Test func transcriptIsScopedToTheRunAndReadableAsWireMessages() {
        let run = plan(tools: ChildProfiles.workerTools)
        #expect(ChildLauncher.sessionFile(dir: run.dir, engine: run.engine).path == "/fixture/native-example/sessions/session.harness-transcript")
    }
}
