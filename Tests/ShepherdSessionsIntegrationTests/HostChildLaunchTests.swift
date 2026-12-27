import Darwin
import Foundation
import os
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdTestSupport
import Testing

/// Which harness a helper starts on, and what its record says when it never starts. The helper is a shell script standing
/// in for Kestrel, and the launch inventory is a fixed snapshot: no account, private folder or network is read.
@Suite(.integrationTimeLimit)
struct HostChildLaunchTests {
    private let scratch = ScratchDirectories()

    /// Speaks just enough of the RPC wire to open a session, take one prompt and settle; `HELPER_FIXTURE` makes it leave
    /// at once (`exit`) or never answer (`hang`).
    private static let helper = #"""
        #!/bin/sh
        case "$HELPER_FIXTURE" in
          exit) echo "fixture: not signed in" >&2; exit 3;;
          hang) exec /bin/sleep 600;;
        esac
        printf '%s\n' '{"type":"extension_ui_request","method":"notify","message":"{\"shepherdChildTools\":[\"read\",\"bash\",\"edit\",\"write\",\"grep\",\"find\",\"ls\"]}"}'
        while IFS= read -r line; do
          id=$(printf '%s' "$line" | /usr/bin/sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
          type=$(printf '%s' "$line" | /usr/bin/sed -n 's/.*"type":"\([^"]*\)".*/\1/p')
          case "$type" in
            get_state) printf '{"type":"response","id":"%s","success":true,"data":{"model":{"provider":"fixture","id":"fixture"}}}\n' "$id";;
            get_available_models) printf '{"type":"response","id":"%s","success":true,"data":{"models":[{"provider":"fixture","id":"fixture"}]}}\n' "$id";;
            prompt)
              printf '{"type":"response","id":"%s","success":true}\n' "$id"
              printf '%s\n' '{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"fixture done"}],"stopReason":"stop"}}'
              printf '%s\n' '{"type":"agent_settled"}';;
            *) printf '{"type":"response","id":"%s","success":true}\n' "$id";;
          esac
        done
        """#

    private typealias Answer = Result<LaunchInventory.Resolution, LaunchInventory.Problem>

    private final class Asked: Sendable {
        let questions = OSAllocatedUnfairLock(initialState: [String]())
        var all: [String] { questions.withLock { $0 } }
    }

    private static func choice(_ engine: AgentEngine, _ model: String = "fixture/fixture") -> LaunchInventory.Choice {
        .init(engine: engine, model: model, levels: nil)
    }

    /// A parent thread on `parent` whose host has the script as Kestrel (unless `kestrel` is off) and `inventory` as what is
    /// ready now.
    private func runtime(parent: String = "kestrel:fixture/fixture", mode: String = "", piModels: [String] = ["fixture/fixture"], kestrel: Bool = true, command: String? = nil,
                         defaults: ChildProfiles.Defaults = .init(), inventory: LaunchInventory = .init(choices: []),
                         asked: Asked = Asked(), slow: Duration? = nil, startBound: TimeInterval = 0.5,
                         unverifiedFirst: Bool = false) throws -> HostChildren {
        let root = try scratch.make("child-launch")
        let profiles = root.appendingPathComponent("profiles")
        try FileManager.default.createDirectory(at: profiles, withIntermediateDirectories: true)
        try ChildProfiles.defaultFiles["worker.md"]?.write(to: profiles.appendingPathComponent("worker.md"), atomically: true, encoding: .utf8)
        try "---\nname: pinned\ndescription: A pinned model\nmodel: fixture/fixture\n---\nFollow the task.\n"
            .write(to: profiles.appendingPathComponent("pinned.md"), atomically: true, encoding: .utf8)
        let script = root.appendingPathComponent("helper.sh")
        try Self.helper.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        var launcher = ChildLauncher(instructionsDirectory: root, userHome: root.path, environment: ["PATH": "/usr/bin:/bin", "HELPER_FIXTURE": mode])
        if kestrel {
            var engine = KestrelEngine(command: [command ?? script.path], home: root.appendingPathComponent("kestrel"))
            engine.endpointProviders = ["fixture"]
            launcher.kestrel = engine
        }
        let parentEngine = AgentEngine.parse(parent).engine
        var configuration = HostChildren.Configuration(agentID: AgentID(), parentEngine: parentEngine, owner: "fixture", cwd: root.path,
            root: root.appendingPathComponent("children"), subagents: profiles, defaults: defaults, userHome: root.path, display: false,
            launcher: launcher, workflowWorker: [])
        configuration.startBound = startBound
        configuration.resolveBound = slow == nil ? 10 : 0.2
        var host = HostChildren.Host(parentModel: { (parent, nil) }, piModels: { piModels }, parentMessages: { [] },
                                     publish: { _ in }, deliver: { _, _, done in done(.accepted) })
        host.resolveLaunch = { model, engine, hint in
            let count = asked.questions.withLock { $0.append("\(engine?.rawValue ?? "any") \(model) parent=\(hint?.rawValue ?? "none")"); return $0.count }
            if unverifiedFirst, count == 1 { return .failure(.checking) }
            if let slow { try? await Task.sleep(for: slow) }
            do throws(LaunchInventory.Problem) { return .success(try inventory.resolve(model, engine: engine, parent: hint)) }
            catch { return .failure(error) }
        }
        let runtime = HostChildren(configuration: configuration, host: host)
        runtime.parentWorking = true
        return runtime
    }

    /// A start blocks its caller, as a tool call's own thread does: never one of the test's.
    private func start(_ runtime: HostChildren, _ call: [String: String] = [:]) async -> Result<String, HostChildren.Failure> {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                do {
                    let receipt = try runtime.start(["task": "fixture task"].merging(call) { $1 }, cancellation: nil)
                    continuation.resume(returning: .success(receipt["id"] as? String ?? ""))
                } catch let failure as HostChildren.Failure {
                    continuation.resume(returning: .failure(failure))
                } catch {
                    continuation.resume(returning: .failure(HostChildren.Failure(String(describing: error))))
                }
            }
        }
    }

    private func only(_ runtime: HostChildren) throws -> HostChildren.Run {
        try #require(runtime.lock.withLock { runtime.runs.values.first })
    }

    private func settled(_ runtime: HostChildren, _ run: HostChildren.Run) async throws {
        try await eventually("the helper closed") { run.closed.isOpen && runtime.lock.withLock { run.process == nil } }
    }

    // MARK: - Which harness

    @Test func emptyPiCatalogDoesNotDescribeOtherHarnesses() async throws {
        let asked = Asked()
        let runtime = try runtime(parent: "", piModels: [], inventory: .init(choices: [Self.choice(.kestrel)]), asked: asked)
        defer { runtime.shutdown() }
        for (model, reason) in [("inherit", "none to inherit"), ("pi:fixture/fixture:high", "provider \"fixture\" isn't loaded in this Pi"),
                                ("antigravity:google/fixture", "thread-only"), ("unknown:fixture/fixture", "can't start helpers")] {
            guard case .failure(let failure) = await start(runtime, ["model": model]) else {
                Issue.record("Unexpected helper for \(model)")
                return
            }
            #expect(failure.description.contains(reason))
            #expect(failure.description.contains(HostChildren.modelRoutes))
            if model.hasPrefix("pi:") { #expect(failure.description.contains("Other harnesses have separate catalogs")) }
        }
        #expect(asked.all.isEmpty)
        #expect(runtime.lock.withLock { runtime.runs.isEmpty })
        _ = try await start(runtime, ["model": "kestrel:fixture/fixture"]).get()
        let run = try only(runtime)
        try await settled(runtime, run)
        #expect(run.model == "kestrel:fixture/fixture" && run.state == "complete")
    }

    @Test func aBareModelInACallRunsOnTheOneReadyHarnessThatOffersItNotOnPi() async throws {
        let asked = Asked()
        // Pi is installed but signed out; only Kestrel is ready.
        let runtime = try runtime(parent: "claude:anthropic/fixture",
                                  inventory: .init(choices: [Self.choice(.kestrel)], problems: [.pi: .noModels]), asked: asked)
        defer { runtime.shutdown() }
        let id = try await start(runtime, ["model": "fixture/fixture"]).get()
        let run = try only(runtime)
        try await settled(runtime, run)
        #expect(run.id == id && run.engine == .kestrel && run.model == "kestrel:fixture/fixture")
        #expect(run.state == "complete" && run.output == "fixture done")
        #expect(asked.all == ["any fixture/fixture parent=claude"])
    }

    @Test func severalReadyHarnessesAreBrokenByTheParentsOrRefused() async throws {
        let both = LaunchInventory(choices: [Self.choice(.pi), Self.choice(.kestrel)])
        let kestrelParent = try runtime(inventory: both)
        defer { kestrelParent.shutdown() }
        _ = try await start(kestrelParent, ["model": "fixture/fixture"]).get()
        let run = try only(kestrelParent)
        try await settled(kestrelParent, run)
        #expect(run.engine == .kestrel && run.state == "complete")

        let claudeParent = try runtime(parent: "claude:anthropic/fixture", inventory: both)
        defer { claudeParent.shutdown() }
        let refused = await start(claudeParent, ["model": "fixture/fixture"])
        #expect(throws: HostChildren.Failure.self) { try refused.get() }
        if case .failure(let failure) = refused {
            #expect(failure.description.contains("Several harnesses offer this model") && failure.description.contains("never on another in its place"))
        }
        #expect(claudeParent.lock.withLock { claudeParent.runs.isEmpty }, "nothing was started")
    }

    @Test func theParentsOwnHarnessIsInheritedWithoutAskingTheInventory() async throws {
        let asked = Asked()
        let runtime = try runtime(asked: asked)
        defer { runtime.shutdown() }
        _ = try await start(runtime).get()
        let run = try only(runtime)
        try await settled(runtime, run)
        #expect(run.engine == .kestrel && run.state == "complete" && asked.all.isEmpty)
    }

    /// A profile's and Settings' model come from a picker, whose bare rows are Pi's: that stays an explicit choice of Pi,
    /// refused when Pi isn't ready rather than moved to the harness that is.
    @Test(arguments: ["profile", "default"])
    func aPickedPiRowStaysPisAndIsRefusedWhenPiIsNotSignedIn(_ source: String) async throws {
        let asked = Asked()
        var defaults = ChildProfiles.Defaults()
        if source == "default" { defaults.model = "fixture/fixture" }
        let runtime = try runtime(defaults: defaults, inventory: .init(choices: [Self.choice(.kestrel)], problems: [.pi: .noModels]), asked: asked)
        defer { runtime.shutdown() }
        let refused = await start(runtime, source == "profile" ? ["agent": "pinned"] : [:])
        guard case .failure(let failure) = refused else {
            Issue.record("a helper started on another harness")
            return
        }
        #expect(failure.description.contains("No models are available") && failure.description.contains("fixture/fixture"))
        #expect(asked.all == ["pi fixture/fixture parent=kestrel"])
        #expect(runtime.lock.withLock { runtime.runs.isEmpty })
    }

    @Test(arguments: [LaunchInventory.Problem.disabled, .notInstalled, .noModels, .checking])
    func aNamedHarnessThatIsNotReadyFailsToTheCaller(_ problem: LaunchInventory.Problem) async throws {
        // Pi offers the same model and is ready: it must not be used in Kestrel's place.
        let runtime = try runtime(inventory: .init(choices: [Self.choice(.pi, "anthropic/fixture")], problems: [.kestrel: problem]))
        defer { runtime.shutdown() }
        let refused = await start(runtime, ["model": "kestrel:anthropic/fixture"])
        guard case .failure(let failure) = refused else {
            Issue.record("a helper started")
            return
        }
        #expect(failure.description.contains(try #require(problem.errorDescription)))
        #expect(runtime.lock.withLock { runtime.runs.isEmpty })
    }

    /// Kestrel doesn't list a provider it reaches through an endpoint this host configured, and there is no sign-in to ask
    /// about: with Kestrel on and installed, the helper's own start checks the model. Kestrel off or missing still refuses.
    @Test func aLocallyConfiguredProviderIsCheckedByTheHelpersOwnStart() async throws {
        let listed = try runtime(inventory: .init(choices: [Self.choice(.kestrel, "anthropic/other")]))
        defer { listed.shutdown() }
        _ = try await start(listed, ["model": "kestrel:fixture/fixture"]).get()
        let run = try only(listed)
        try await settled(listed, run)
        #expect(run.engine == .kestrel && run.state == "complete")

        let off = try runtime(inventory: .init(choices: [Self.choice(.pi)], problems: [.kestrel: .disabled]))
        defer { off.shutdown() }
        let refused = await start(off, ["model": "kestrel:fixture/fixture"])
        #expect(throws: HostChildren.Failure.self) { try refused.get() }
        #expect(off.lock.withLock { off.runs.isEmpty })
    }

    @Test func aHarnessThisHostDoesNotHaveIsRefusedBeforeAnythingIsAsked() async throws {
        let asked = Asked()
        let runtime = try runtime(kestrel: false, inventory: .init(choices: [Self.choice(.pi)]), asked: asked)
        defer { runtime.shutdown() }
        let refused = await start(runtime, ["model": "kestrel:fixture/fixture"])
        #expect(throws: HostChildren.Failure.self) { try refused.get() }
        #expect(asked.all.isEmpty && runtime.lock.withLock { runtime.runs.isEmpty })
    }

    @Test func anUnverifiedAnswerIsAskedOnceMoreAndThenToldToTheCaller() async throws {
        let asked = Asked()
        let recovers = try runtime(inventory: .init(choices: [Self.choice(.kestrel)]), asked: asked, unverifiedFirst: true)
        defer { recovers.shutdown() }
        _ = try await start(recovers, ["model": "kestrel:fixture/fixture"]).get()
        let run = try only(recovers)
        try await settled(recovers, run)
        #expect(asked.all.count == 2 && run.state == "complete", "it started after the second answer")

        let again = Asked()
        let never = try runtime(inventory: .init(choices: [Self.choice(.pi, "anthropic/fixture")], problems: [.kestrel: .checking]), asked: again)
        defer { never.shutdown() }
        let refused = await start(never, ["model": "kestrel:anthropic/fixture"])
        #expect(throws: HostChildren.Failure.self) { try refused.get() }
        #expect(again.all.count == 2 && never.lock.withLock { never.runs.isEmpty })
    }

    @Test func anInventoryThatNeverAnswersReadsAsUnverifiedWithinItsBound() async throws {
        let runtime = try runtime(inventory: .init(choices: [Self.choice(.kestrel)]), slow: .seconds(5))
        defer { runtime.shutdown() }
        let before = ContinuousClock.now
        let refused = await start(runtime, ["model": "kestrel:fixture/fixture"])
        #expect(ContinuousClock.now - before < .seconds(3))
        guard case .failure(let failure) = refused else {
            Issue.record("a helper started unverified")
            return
        }
        #expect(failure.description.contains(try #require(LaunchInventory.Problem.checking.errorDescription)))
        #expect(runtime.lock.withLock { runtime.runs.isEmpty })
    }

    @Test func startsThatNameOneModelAtOnceAskTheInventoryOnce() async throws {
        let asked = Asked()
        let runtime = try runtime(inventory: .init(choices: [Self.choice(.kestrel)]), asked: asked, slow: .milliseconds(100))
        defer { runtime.shutdown() }
        async let first = start(runtime, ["model": "kestrel:fixture/fixture"])
        async let second = start(runtime, ["model": "kestrel:fixture/fixture"])
        // Both joined the first question, or the second came after it was answered: never more than two, never zero.
        _ = await (first, second)
        #expect((1...2).contains(asked.all.count))
    }

    // MARK: - A helper that never starts

    @Test func aHelperThatExitsWhileStartingFailsWithWhatItSaid() async throws {
        let runtime = try runtime(mode: "exit")
        defer { runtime.shutdown() }
        let refused = await start(runtime)
        guard case .failure(let failure) = refused else {
            Issue.record("the start was accepted")
            return
        }
        let run = try only(runtime)
        try await settled(runtime, run)
        #expect(failure.description.contains("exited before clean settlement (3)") && failure.description.contains("not signed in"))
        #expect(run.state == "failed" && run.exitCode == 3 && run.endedAt != nil && !run.live)
    }

    @Test func aHelperThatNeverAnswersIsStoppedAtItsStartBoundAndReadsFailed() async throws {
        let runtime = try runtime(mode: "hang")
        defer { runtime.shutdown() }
        let before = ContinuousClock.now
        let refused = await start(runtime)
        #expect(ContinuousClock.now - before < .seconds(8))
        guard case .failure(let failure) = refused else {
            Issue.record("the start was accepted")
            return
        }
        let run = try only(runtime)
        try await settled(runtime, run)
        #expect(failure.description.contains("Kestrel didn't finish starting the helper in time"))
        #expect(run.state == "failed", "the host gave up on it: nobody stopped it")
        #expect(run.error == failure.description && run.endedAt != nil && !run.live)
        #expect(!FileManager.default.fileExists(atPath: run.dir.appendingPathComponent("writer").path))
    }

    @Test func aMissingEngineFailsTheStartInsteadOfLeavingItQueued() async throws {
        let runtime = try runtime(command: "/nonexistent/shepherd-fixture-kestrel")
        defer { runtime.shutdown() }
        let refused = await start(runtime)
        #expect(throws: HostChildren.Failure.self) { try refused.get() }
        let run = try only(runtime)
        try await settled(runtime, run)
        #expect(run.state == "failed" && run.exitCode == 127 && !run.live)
    }

    @Test func stoppingAHelperWhileItStartsStillReadsStopped() async throws {
        let runtime = try runtime(mode: "hang", startBound: 30)
        defer { runtime.shutdown() }
        async let refused = start(runtime)
        try await eventually("the helper's process") { runtime.lock.withLock { runtime.runs.values.first?.process != nil } }
        let run = try only(runtime)
        Thread.detachNewThread { runtime.cancel(run) }
        _ = await refused
        try await settled(runtime, run)
        #expect(run.state == "stopped" && run.error == "Cancelled")
    }
}
