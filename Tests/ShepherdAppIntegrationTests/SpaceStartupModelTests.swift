import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdTestSupport
import Testing
@testable import ShepherdApp
@testable import ShepherdSessions

@Suite("Space startup model", .mainActorExclusive)
@MainActor
struct SpaceStartupModelTests {
    @Test func theSavedParentChoiceReachesANewChildThreadOnItsOwnHarness() async throws {
        try StubPi.installAsEngine()
        let app = try AppHarness(modelCatalog: { NewThreadComposerTests.models })
        defer { app.stop() }
        app.settings.harnesses = ["kestrel": true]
        app.server.harnesses[.kestrel] = NewDesignHarnessTests.ListedKestrel()
        let root = app.dir.appendingPathComponent("workspace")
        let nested = root.appendingPathComponent("child")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let parent = Fixture.space("Workspace", path: root.path)
        let child = Fixture.space("Child", path: nested.path)
        let vm = try await app.start(with: ShepherdState(spaces: [parent, child]))
        app.server.setHarnesses(["kestrel": true])
        let settings = vm.projects
        _ = await settings.load(vm.projectsSources)
        let row = try #require(settings.rows.first { $0.project.projectID == parent.id })
        await settings.open(row)
        await settings.navigate(.category(.pi))
        try await eventuallyOnMain("the parent's form") { settings.formEditable }
        let field = try #require(settings.formGroups.flatMap(\.rows).first { $0.key == "defaultModel" })
        settings.setForm(field, "kestrel:acme/large")
        await settings.save()
        #expect(!settings.dirty && settings.fileError == nil)

        vm.openNewThread()
        let draft = vm.newThread
        draft.choose(host: nil, space: child.id, vm: vm)
        try await eventuallyOnMain("the child space defaults") { !draft.loadingDefaults }
        #expect(draft.model == "kestrel:acme/large")
        draft.prompt = "Plan a checkout"
        draft.send(vm)
        try await eventuallyOnMain("the child thread") { vm.selectedAgentID != nil && !draft.starting }
        let agent = try #require(vm.state.agents.first { $0.id == vm.selectedAgentID })
        #expect(agent.spaceID == child.id && agent.engine == .kestrel && agent.model == "acme/large")
    }
}
