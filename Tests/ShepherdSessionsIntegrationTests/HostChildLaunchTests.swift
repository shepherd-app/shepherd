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
    /// at once (`exit`), never answer (`hang`), finish its turn without acknowledging the prompt (`noack`), take the prompt
    /// and say nothing (`mute`), take it and say nothing while ignoring SIGTERM (`defiant`), finish a message and then
    /// refuse the prompt (`weak-negative`), refuse the prompt before its turn (`reluctant`), refuse it and hang (`refuse`,
    /// `reject-hang`), refuse it and leave (`refuse-exit`), or die on it (`die-on-prompt`).
    private static let helper = #"""
        #!/bin/sh
        run_dir=""
        while [ "$#" -gt 0 ]; do
          if [ "$1" = "--session-dir" ]; then shift; run_dir="$1"; fi
          shift
        done
        case "$HELPER_FIXTURE" in
          exit) echo "fixture: not signed in" >&2; exit 3;;
          hang) exec /bin/sleep 600;;
          defiant) trap '' TERM;;
        esac
        printf '%s\n' '{"type":"extension_ui_request","method":"notify","message":"{\"shepherdChildTools\":[\"read\",\"bash\",\"edit\",\"write\",\"grep\",\"find\",\"ls\"]}"}'
        while IFS= read -r line; do
          id=$(printf '%s' "$line" | /usr/bin/sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
          type=$(printf '%s' "$line" | /usr/bin/sed -n 's/.*"type":"\([^"]*\)".*/\1/p')
          message=$(printf '%s' "$line" | /usr/bin/sed -n 's/.*"message":"\([^"]*\)".*/\1/p')
          case "$type" in
            get_state)
              if [ -n "$SHEPHERD_CODEX_CHILD_DIR" ]; then
                effort=high
                if [ "$SHEPHERD_CODEX_MODEL" = clamped ]; then effort=low; fi
                printf '{"type":"response","id":"%s","success":true,"data":{"model":{"provider":"openai","id":"%s"},"sessionFile":"%s/sessions/session.harness-transcript","thinkingLevel":"%s"}}\n' "$id" "$SHEPHERD_CODEX_MODEL" "$SHEPHERD_CODEX_CHILD_DIR" "$effort"
              else
                printf '{"type":"response","id":"%s","success":true,"data":{"model":{"provider":"fixture","id":"fixture"}}}\n' "$id"
              fi;;
            get_available_thinking_levels)
              levels='"low","high"'
              if [ "$SHEPHERD_CODEX_MODEL" = dropped ]; then levels='"low"'; fi
              printf '{"type":"response","id":"%s","success":true,"data":{"levels":[%s]}}\n' "$id" "$levels";;
            get_available_models) printf '{"type":"response","id":"%s","success":true,"data":{"models":[{"provider":"fixture","id":"fixture"}]}}\n' "$id";;
            prompt)
              if [ -n "$SHEPHERD_CODEX_CHILD_DIR" ]; then echo prompt >> "$SHEPHERD_CODEX_CHILD_DIR/prompts"; fi
              case "$HELPER_FIXTURE" in
                mute|defiant) continue;;
                opening-refusal-steer)
                  if [ "$message" = opening-refusal ]; then
                    printf '{"type":"response","id":"%s","success":false,"error":"opening prompt refused"}\n' "$id"
                    continue
                  fi
                  if [ "$message" = accepted-steer ]; then
                    printf '%s\n' '{"type":"agent_start"}'
                    printf '{"type":"response","id":"%s","success":true}\n' "$id"
                    continue
                  fi;;
                error-no-tools)
                  printf '{"type":"response","id":"%s","success":true}\n' "$id"
                  printf '%s\n' '{"type":"message_end","message":{"role":"assistant","content":[],"stopReason":"error","errorMessage":"fixture provider failure"}}'
                  printf '%s\n' '{"type":"agent_settled"}'
                  continue;;
                resume-negative-then-start|resume-negative-no-evidence)
                  if [ -f "$run_dir/resume-fixture" ]; then
                    printf '{"type":"response","id":"%s","success":false,"error":"resume prompt refused"}\n' "$id"
                    if [ "$HELPER_FIXTURE" = resume-negative-then-start ]; then
                      printf '{"type":"agent_start","operationID":"%s"}\n' "$id"
                      printf '%s\n' '{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"resumed"}],"stopReason":"stop"}}'
                      printf '%s\n' '{"type":"agent_settled"}'
                      exit 0
                    fi
                    exec /bin/sleep 600
                  fi
                  : > "$run_dir/resume-fixture";;
                agent_start|turn_start) printf '{"type":"%s"}\n' "$HELPER_FIXTURE"; continue;;
                weak-negative)
                  printf '%s\n' '{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"fixture weak"}],"stopReason":"stop"}}'
                  printf '{"type":"response","id":"%s","success":false,"error":"negative acknowledgement"}\n' "$id"
                  continue;;
                reluctant)
                  printf '{"type":"response","id":"%s","success":false,"error":"negative acknowledgement"}\n' "$id"
                  printf '%s\n' '{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"fixture done"}],"stopReason":"stop"}}'
                  printf '%s\n' '{"type":"agent_settled"}'
                  continue;;
                reject-hang|refuse)
                  printf '{"type":"response","id":"%s","success":false,"error":"refused: fixture busy"}\n' "$id"
                  exec /bin/sleep 600;;
                refuse-exit)
                  printf '{"type":"response","id":"%s","success":false,"error":"refused: fixture busy"}\n' "$id"
                  exit 3;;
                die-on-prompt) echo "fixture: died on prompt" >&2; exit 3;;
                die-on-resume)
                  if [ -f "$run_dir/resume-fixture" ]; then echo "fixture: answer may have been consumed" >&2; exit 3; fi
                  : > "$run_dir/resume-fixture";;
                mute-resume)
                  if [ -f "$run_dir/resume-fixture" ]; then : > "$run_dir/resume-waiting"; continue; fi
                  : > "$run_dir/resume-fixture";;
              esac
              if [ "$HELPER_FIXTURE" != noack ]; then printf '{"type":"response","id":"%s","success":true}\n' "$id"; fi
              printf '%s\n' '{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"fixture done"}],"stopReason":"stop"}}'
              printf '%s\n' '{"type":"agent_settled"}'
              if [ "$HELPER_FIXTURE" = die-on-resume ] || [ "$HELPER_FIXTURE" = mute-resume ] \
                || [ "$HELPER_FIXTURE" = resume-negative-then-start ] || [ "$HELPER_FIXTURE" = resume-negative-no-evidence ]; then exit 0; fi
              ;;
            *) printf '{"type":"response","id":"%s","success":true}\n' "$id";;
          esac
        done
        """#

    private typealias Answer = Result<LaunchInventory.Resolution, LaunchInventory.Problem>

    private final class Asked: Sendable {
        let questions = OSAllocatedUnfairLock(initialState: [String]())
        let cancelled = ChildGate()
        var all: [String] { questions.withLock { $0 } }
    }

    private static func choice(_ engine: AgentEngine, _ model: String = "fixture/fixture", levels: [ThinkingLevel]? = nil) -> LaunchInventory.Choice {
        .init(engine: engine, model: model, levels: levels)
    }

    /// A parent thread on `parent` whose host has the script as Kestrel (unless `kestrel` is off) and `inventory` as what is
    /// ready now.
    private func runtime(parent: String = "kestrel:fixture/fixture", mode: String = "", kestrel: Bool = true, command: String? = nil,
                         defaults: ChildProfiles.Defaults = .init(), inventory: LaunchInventory = .init(choices: []),
                         asked: Asked = Asked(), slow: Duration? = nil, startBound: TimeInterval = 0.5,
                         unverifiedFirst: Bool = false, piModels: [String] = ["fixture/fixture"], codex: Bool = false,
                         claude: Bool = false, muse: Bool = false,
                         promptBound: TimeInterval = 0.5, resolveBound: TimeInterval? = nil, hold: ChildGate? = nil, secondHold: ChildGate? = nil,
                         delivered: OSAllocatedUnfairLock<[String]>? = nil) throws -> HostChildren {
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
        if codex {
            let found = CodexInstallation.Status.ready(version: "0.154.0", binary: URL(fileURLWithPath: "/fixture/bin/codex"))
            launcher.codex = CodexHarness(home: root.appendingPathComponent("codex"), discovery: CodexDiscovery(found: found), executable: script)
        }
        if claude {
            launcher.claude = ClaudeHarness(support: root)
        }
        if muse {
            // An installed Muse is a version tree the runtime store accepts; admission never runs it.
            let helpers = root.appendingPathComponent("harnesses/muse/versions/1.0.0-R100.1/Helpers")
            try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
            try Data(#"{"active":"1.0.0-R100.1"}"#.utf8).write(to: root.appendingPathComponent("harnesses/muse/current.json"))
            let binary = helpers.appendingPathComponent("muse")
            try "#!/bin/sh\nexit 0\n".write(to: binary, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
            launcher.muse = MuseHarness(home: root.appendingPathComponent("muse"))
        }
        let parentEngine = AgentEngine.parse(parent).engine
        var configuration = HostChildren.Configuration(agentID: AgentID(), parentEngine: parentEngine, owner: "fixture", cwd: root.path,
            root: root.appendingPathComponent("children"), subagents: profiles, defaults: defaults, userHome: root.path, display: false,
            launcher: launcher, workflowWorker: [])
        configuration.startBound = startBound
        configuration.promptBound = promptBound
        configuration.resolveBound = resolveBound ?? (slow == nil ? 10 : 0.2)
        var host = HostChildren.Host(parentModel: { (parent, nil) }, piModels: { piModels }, parentMessages: { [] },
                                     publish: { _ in }, deliver: { content, _, done in delivered?.withLock { $0.append(content) }; done(.accepted) })
        host.resolveLaunch = { model, engine in
            let count = asked.questions.withLock { $0.append("\(engine.rawValue) \(model)"); return $0.count }
            if let gate = count == 1 ? hold : count == 2 ? secondHold : nil {
                // A blocking discovery can outlive cancellation. Observe cancellation immediately,
                // but return its stale answer only when the test explicitly releases the probe.
                await withTaskCancellationHandler {
                    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                        Thread.detachNewThread { gate.wait(timeout: 10); done.resume() }
                    }
                } onCancel: { asked.cancelled.open() }
            }
            if unverifiedFirst, count == 1 { return .failure(.checking) }
            if let slow { try? await Task.sleep(for: slow) }
            do throws(LaunchInventory.Problem) { return .success(try inventory.resolve(model, engine: engine)) }
            catch { return .failure(error) }
        }
        let runtime = HostChildren(configuration: configuration, host: host)
        runtime.parentWorking = true
        return runtime
    }

    /// A start blocks its caller, as a tool call's own thread does: never one of the test's.
    private func start(_ runtime: HostChildren, _ call: [String: String] = [:], cancellation: ToolCallCancellation? = nil) async -> Result<String, HostChildren.Failure> {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                do {
                    let receipt = try runtime.start(["task": "fixture task"].merging(call) { $1 }, cancellation: cancellation)
                    continuation.resume(returning: .success(receipt["id"] as? String ?? ""))
                } catch let failure as HostChildren.Failure {
                    continuation.resume(returning: .failure(failure))
                } catch {
                    continuation.resume(returning: .failure(HostChildren.Failure(String(describing: error))))
                }
            }
        }
    }

    private func steer(_ runtime: HostChildren, _ run: HostChildren.Run, _ message: String) async -> Result<Void, HostChildren.Failure> {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                do {
                    _ = try runtime.send(run, message)
                    continuation.resume(returning: .success(()))
                } catch let failure as HostChildren.Failure {
                    continuation.resume(returning: .failure(failure))
                } catch {
                    continuation.resume(returning: .failure(HostChildren.Failure(String(describing: error))))
                }
            }
        }
    }

    /// Where a call's model and thinking would start a helper, without starting one.
    private func resolve(_ runtime: HostChildren, _ model: String?, thinking: String? = nil, profile: ChildProfiles.Profile? = nil) async -> Result<String, HostChildren.Failure> {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                do {
                    let route = try runtime.resolveModel(profile: profile, explicit: model, effort: thinking)
                    continuation.resume(returning: .success(route.engine.rawValue + ":" + route.model))
                } catch let failure as HostChildren.Failure {
                    continuation.resume(returning: .failure(failure))
                } catch {
                    continuation.resume(returning: .failure(HostChildren.Failure(String(describing: error))))
                }
            }
        }
    }

    private func ask(_ runtime: HostChildren, _ model: String = "fixture/fixture", cancellation: ToolCallCancellation? = nil) async -> Answer {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread { continuation.resume(returning: runtime.askInventory(model, engine: .kestrel, cancellation: cancellation)) }
        }
    }

    private func refusal(_ result: Result<String, HostChildren.Failure>) -> String {
        if case .failure(let failure) = result { return failure.description }
        Issue.record("it was accepted: \(result)")
        return ""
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
        let runtime = try runtime(parent: "", inventory: .init(choices: [Self.choice(.kestrel)], problems: [.pi: .noModels]), asked: asked, piModels: [])
        defer { runtime.shutdown() }
        for (model, reason) in [("inherit", "none to inherit"), ("pi:fixture/fixture:high", "Provider \"fixture\" isn't loaded in the cached Pi picker"),
                                ("antigravity:google/fixture", "thread-only"), ("unknown:fixture/fixture", "can't start helpers")] {
            guard case .failure(let failure) = await start(runtime, ["model": model]) else {
                Issue.record("Unexpected helper for \(model)")
                return
            }
            #expect(failure.description.contains(reason))
            #expect(failure.description.contains(HostChildren.modelRoutes))
            if model.hasPrefix("pi:") { #expect(failure.description.contains("Other harnesses have separate catalogs")) }
        }
        #expect(asked.all == ["pi fixture/fixture"], "only the pinned Pi request can probe")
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
        #expect(asked.all.sorted() == ["kestrel fixture/fixture", "pi fixture/fixture"], "only the harnesses a helper can run on here")
    }

    @Test(arguments: ["call", "profile", "default"])
    func pinnedPiUsesLiveDiscoveryEvenWhenThePickerIsEmpty(_ source: String) async throws {
        let asked = Asked()
        let explicit = source == "call" ? "pi:fixture/fixture" : nil
        let profile = source == "profile" ? ChildProfiles.Profile(name: "pinned", source: "shepherd", model: "fixture/fixture") : nil
        let defaults = ChildProfiles.Defaults(model: source == "default" ? "fixture/fixture" : nil)
        let live = try runtime(defaults: defaults, inventory: .init(choices: [Self.choice(.pi), Self.choice(.kestrel)]),
                               asked: asked, piModels: [])
        defer { live.shutdown() }
        #expect(try await resolve(live, explicit, profile: profile).get() == "pi:fixture/fixture")
        #expect(asked.all == ["pi fixture/fixture"])
        let unavailable = try runtime(defaults: defaults,
            inventory: .init(choices: [Self.choice(.kestrel)], problems: [.pi: .unavailable]), asked: asked, piModels: [])
        defer { unavailable.shutdown() }
        let reason = refusal(await resolve(unavailable, explicit, profile: profile))
        let unavailableReason = try #require(LaunchInventory.Problem.unavailable.errorDescription)
        #expect(reason.contains("pi:fixture/fixture") && reason.contains(unavailableReason))
        #expect(asked.all == ["pi fixture/fixture", "pi fixture/fixture"], "no alternative route was probed")
    }

    @Test func stalePickerCannotDropThePiParentOrAuthorizeAChargeElsewhere() async throws {
        let live = try runtime(parent: "fixture/fixture", inventory: .init(choices: [Self.choice(.pi), Self.choice(.kestrel)]), piModels: [])
        defer { live.shutdown() }
        #expect(try await resolve(live, "fixture/fixture").get() == "pi:fixture/fixture")
        let unsure = try runtime(parent: "fixture/fixture",
                                 inventory: .init(choices: [Self.choice(.kestrel)], problems: [.pi: .checking]), piModels: [])
        defer { unsure.shutdown() }
        #expect(refusal(await start(unsure, ["model": "fixture/fixture"])).contains(try #require(LaunchInventory.Problem.checking.errorDescription)))
        #expect(unsure.lock.withLock { unsure.runs.isEmpty })
    }

    @Test func everyDocumentedHelperRouteResolvesWhenItsHarnessIsReady() async throws {
        // The routes the helper guidance names, each through live admission: nothing is guessed.
        let asked = Asked()
        let inventory = LaunchInventory(choices: [
            Self.choice(.pi), Self.choice(.codex, "openai/gpt-5"), Self.choice(.claude, "anthropic/opus"),
            Self.choice(.muse, "meta/maverick"), Self.choice(.kestrel, "anthropic/fixture"),
        ])
        let runtime = try runtime(inventory: inventory, asked: asked, codex: true, claude: true, muse: true)
        defer { runtime.shutdown() }
        for model in ["pi:fixture/fixture", "codex:openai/gpt-5", "claude:anthropic/opus", "muse:meta/maverick", "kestrel:anthropic/fixture"] {
            #expect(try await resolve(runtime, model).get() == model)
        }
        #expect(asked.all == ["pi fixture/fixture", "codex openai/gpt-5", "claude anthropic/opus", "muse meta/maverick", "kestrel anthropic/fixture"])
        #expect(runtime.lock.withLock { runtime.runs.isEmpty })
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
        #expect(asked.all == ["pi fixture/fixture"])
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

    // MARK: - Thread-only harnesses

    @Test func aThreadOnlyHarnessNeitherCompetesForNorBlocksAHelpersModel() async throws {
        // Pi and Antigravity both list it: only Pi can run a helper, so there is nothing ambiguous.
        let asked = Asked()
        let both = try runtime(parent: "claude:anthropic/fixture",
                               inventory: .init(choices: [Self.choice(.pi, "google/fixture"), Self.choice(.antigravity, "google/fixture")]),
                               asked: asked, piModels: ["google/fixture"])
        defer { both.shutdown() }
        #expect(try await resolve(both, "google/fixture").get() == "pi:google/fixture")
        #expect(!asked.all.contains { $0.hasPrefix("antigravity") })

        // Antigravity can't be verified right now, and is the parent: Pi's route stands, and Antigravity is never asked.
        let again = Asked()
        let unverified = try runtime(parent: "antigravity:google/fixture",
                                     inventory: .init(choices: [Self.choice(.pi, "google/fixture")], problems: [.antigravity: .checking]),
                                     asked: again, piModels: ["google/fixture"])
        defer { unverified.shutdown() }
        #expect(try await resolve(unverified, "google/fixture").get() == "pi:google/fixture")
        #expect(!again.all.contains { $0.hasPrefix("antigravity") })
    }

    @Test(arguments: ["antigravity:google/fixture", "custom:google/fixture"])
    func aNamedHarnessThatCannotRunHelpersIsRefusedWithoutAsking(_ model: String) async throws {
        let asked = Asked()
        let runtime = try runtime(inventory: .init(choices: [Self.choice(.antigravity, "google/fixture"), Self.choice(.pi, "google/fixture")]),
                                  asked: asked, piModels: ["google/fixture"])
        defer { runtime.shutdown() }
        let refused = await start(runtime, ["model": model])
        #expect(throws: HostChildren.Failure.self) { try refused.get() }
        #expect(asked.all.isEmpty && runtime.lock.withLock { runtime.runs.isEmpty })
    }

    @Test func aParentOnAThreadOnlyHarnessHasNothingToInherit() async throws {
        let runtime = try runtime(parent: "antigravity:google/fixture")
        defer { runtime.shutdown() }
        #expect(refusal(await resolve(runtime, nil)).contains("Antigravity"))
    }

    // MARK: - The call's thinking level

    @Test func aLevelTheCallAsksForIsRefusedUnlessTheHarnessReportsIt() async throws {
        let known = try runtime(inventory: .init(choices: [Self.choice(.kestrel, levels: [.off, .low, .high])]))
        defer { known.shutdown() }
        #expect(try await resolve(known, "kestrel:fixture/fixture", thinking: "high").get() == "kestrel:fixture/fixture")
        #expect(try await resolve(known, "kestrel:fixture/fixture:low").get() == "kestrel:fixture/fixture")
        #expect(refusal(await resolve(known, "kestrel:fixture/fixture", thinking: "max")).contains("doesn't support"))
        #expect(refusal(await resolve(known, "kestrel:fixture/fixture:max")).contains("off, low, high"))
        // The argument, not the model's suffix, is the level that runs.
        #expect(refusal(await resolve(known, "kestrel:fixture/fixture:low", thinking: "max")).contains("doesn't support"))
        let refused = await start(known, ["model": "kestrel:fixture/fixture", "thinking": "max"])
        #expect(throws: HostChildren.Failure.self) { try refused.get() }
        #expect(known.lock.withLock { known.runs.isEmpty }, "refused before anything started")

        let unknown = try runtime(inventory: .init(choices: [Self.choice(.kestrel)]))
        defer { unknown.shutdown() }
        #expect(refusal(await resolve(unknown, "kestrel:fixture/fixture", thinking: "high")).contains("hasn't reported"))
        #expect(try await resolve(unknown, "kestrel:fixture/fixture").get() == "kestrel:fixture/fixture", "omitted stays omitted")
    }

    @Test func codexIsNotStartedOnALevelItWouldDrop() async throws {
        let runtime = try runtime(inventory: .init(choices: [Self.choice(.codex, "openai/fixture", levels: [.low, .medium, .high, .xhigh])]), codex: true)
        defer { runtime.shutdown() }
        #expect(try await resolve(runtime, "codex:openai/fixture", thinking: "xhigh").get() == "codex:openai/fixture")
        #expect(refusal(await resolve(runtime, "codex:openai/fixture", thinking: "max")).contains("on Codex doesn't support"))
        #expect(refusal(await resolve(runtime, "codex:openai/fixture:max")).contains("on Codex doesn't support"))
        let refused = await start(runtime, ["model": "codex:openai/fixture", "thinking": "max"])
        #expect(throws: HostChildren.Failure.self) { try refused.get() }
        #expect(runtime.lock.withLock { runtime.runs.isEmpty })
    }

    @Test(arguments: ["clamped", "dropped", "supported"])
    func actualCodexEffortMustStillBeAppliedAndSupportedBeforeThePrompt(_ id: String) async throws {
        let model = "openai/" + id
        let runtime = try runtime(inventory: .init(choices: [Self.choice(.codex, model, levels: [.high])]), codex: true)
        defer { runtime.shutdown() }
        let call = id == "clamped" ? ["model": "codex:" + model, "thinking": "high"] : ["model": "codex:" + model + ":high"]
        let result = await start(runtime, call)
        let run = try only(runtime)
        try await settled(runtime, run)
        let file = run.dir.appendingPathComponent("prompts")
        #expect(runtime.descriptor(run)["requestedThinking"] as? String == "high")
        if id == "supported" {
            #expect(try result.get() == run.id)
            #expect(try String(contentsOf: file, encoding: .utf8) == "prompt\n")
        } else {
            #expect(refusal(result).contains("did not confirm support and selection of thinking high"))
            #expect(!FileManager.default.fileExists(atPath: file.path))
            #expect(run.state == "failed")
        }
    }

    @Test func theLevelNeverChoosesTheHarness() async throws {
        // Pi could do max and the parent's Kestrel can't: the route is Kestrel's, so the level is refused, not moved to Pi.
        let runtime = try runtime(inventory: .init(choices: [Self.choice(.pi, levels: [.max]), Self.choice(.kestrel, levels: [.low])]))
        defer { runtime.shutdown() }
        #expect(try await resolve(runtime, "fixture/fixture").get() == "kestrel:fixture/fixture")
        #expect(refusal(await resolve(runtime, "fixture/fixture", thinking: "max")).contains("on Kestrel doesn't support"))
    }

    @Test func claudeMinimalIsAdmittedAsTheLowItLaunchesWith() async throws {
        // Claude has no minimal effort: Shepherd launches it as low, so admission checks low.
        // A routed Pi sends the call's raw intent (thinking argument or :minimal suffix); the
        // harness is already chosen, so the mapping never selects one.
        let wide = try runtime(inventory: .init(choices: [Self.choice(.claude, "anthropic/fixture", levels: [.off, .low, .medium, .high, .xhigh, .max])]), claude: true)
        defer { wide.shutdown() }
        #expect(try await resolve(wide, "claude:anthropic/fixture", thinking: "minimal").get() == "claude:anthropic/fixture")
        #expect(try await resolve(wide, "claude:anthropic/fixture:minimal").get() == "claude:anthropic/fixture")
        // A bare model that resolves to Claude maps only after harness selection ...
        #expect(try await resolve(wide, "anthropic/fixture", thinking: "minimal").get() == "claude:anthropic/fixture")
        #expect(try await resolve(wide, "anthropic/fixture:minimal").get() == "claude:anthropic/fixture")
        // ... and a level Claude truly lacks still refuses.
        let narrow = try runtime(inventory: .init(choices: [Self.choice(.claude, "anthropic/fixture", levels: [.low])]), claude: true)
        defer { narrow.shutdown() }
        #expect(try await resolve(narrow, "claude:anthropic/fixture", thinking: "minimal").get() == "claude:anthropic/fixture")
        #expect(refusal(await resolve(narrow, "claude:anthropic/fixture", thinking: "high")).contains("on Claude Code doesn't support"))
    }

    @Test func minimalStaysMinimalOffClaude() async throws {
        // Non-Claude control: the minimal mapping is Claude's alone.
        let control = try runtime(inventory: .init(choices: [Self.choice(.kestrel, levels: [.low]), Self.choice(.pi, "fixture/fixture", levels: [.minimal, .low])]))
        defer { control.shutdown() }
        #expect(try await resolve(control, "pi:fixture/fixture", thinking: "minimal").get() == "pi:fixture/fixture")
        #expect(refusal(await resolve(control, "kestrel:fixture/fixture", thinking: "minimal")).contains("on Kestrel doesn't support"))
        // Effort never breaks a tie between harnesses either.
        let split = try runtime(inventory: .init(choices: [Self.choice(.claude, "anthropic/fixture", levels: [.low]),
                                                           Self.choice(.pi, "anthropic/fixture", levels: [.minimal])]), claude: true)
        defer { split.shutdown() }
        #expect(refusal(await resolve(split, "anthropic/fixture", thinking: "minimal")).contains("Several harnesses"))
    }

    @Test func launchedEffortMapsOnlyClaudeMinimal() {
        #expect(HostChildren.launchedEffort("minimal", on: .claude) == "low")
        #expect(HostChildren.launchedEffort("low", on: .claude) == "low")
        for engine in [AgentEngine.pi, .codex, .kestrel, .muse] {
            #expect(HostChildren.launchedEffort("minimal", on: engine) == "minimal")
        }
    }

    @Test func aLevelOnAnInheritedModelIsCheckedWithTheParentsHarness() async throws {
        let asked = Asked()
        let runtime = try runtime(inventory: .init(choices: [Self.choice(.kestrel, levels: [.low])]), asked: asked)
        defer { runtime.shutdown() }
        #expect(try await resolve(runtime, nil, thinking: "low").get() == "kestrel:fixture/fixture")
        #expect(refusal(await resolve(runtime, nil, thinking: "high")).contains("doesn't support"))
        #expect(asked.all == ["kestrel fixture/fixture", "kestrel fixture/fixture"])
    }

    // MARK: - A lookup that outlives its waiters

    @Test func aTimedOutLookupExpiresSoTheNextStartAsksAfresh() async throws {
        let asked = Asked(), hold = ChildGate()
        let runtime = try runtime(inventory: .init(choices: [Self.choice(.kestrel)]), asked: asked, resolveBound: 0.2, hold: hold)
        defer { hold.open(); runtime.shutdown() }
        #expect(await ask(runtime) == .failure(.checking))
        #expect(runtime.handoffBlocker == nil && runtime.lock.withLock { runtime.resolving.isEmpty && runtime.lookupWaiters == 0 },
                "nothing waits on it, so it holds nothing")
        #expect(asked.cancelled.isOpen, "the timeout reached the underlying discovery task")
        // The first question is still unanswered. This one is its own, and is answered.
        #expect(try await ask(runtime).get().choice.engine == .kestrel)
        #expect(asked.all.count == 2)
        // The late answer reaches nobody and replaces nothing.
        hold.open()
        #expect(try await ask(runtime).get().choice.engine == .kestrel)
        #expect(runtime.handoffBlocker == nil && runtime.lock.withLock { runtime.resolving.isEmpty })
    }

    @Test(arguments: [true, false])
    func cancellingTheFinalWaiterFencesEvenALateCheckingReply(_ checking: Bool) async throws {
        let asked = Asked(), firstGate = ChildGate(), nextGate = ChildGate(), cancellation = ToolCallCancellation()
        let runtime = try runtime(inventory: .init(choices: [Self.choice(.kestrel)]), asked: asked,
                                  unverifiedFirst: checking, hold: firstGate, secondHold: nextGate)
        defer { firstGate.open(); nextGate.open(); runtime.shutdown() }
        async let first = ask(runtime, cancellation: cancellation)
        try await eventually("first probe entered") { asked.all.count == 1 }
        let retired = try #require(runtime.lock.withLock { runtime.resolving.values.first })
        let old = try #require(runtime.lock.withLock { retired.task })
        cancellation.cancel()
        #expect(await first == .failure(.checking))
        #expect(old.isCancelled && asked.cancelled.isOpen)
        async let replacement = ask(runtime)
        try await eventually("retry gets its own discovery") { asked.all.count == 2 }
        let fresh = try #require(runtime.lock.withLock { runtime.resolving.values.first })
        firstGate.open()
        await old.value
        #expect(retired.result == nil && !retired.gate.isOpen)
        #expect(asked.all.count == 2, "a cancelled checking response cannot issue another probe")
        #expect(runtime.lock.withLock { runtime.resolving.values.first === fresh && !fresh.gate.isOpen })
        nextGate.open()
        #expect(try await replacement.get().choice.engine == .kestrel)
        #expect(runtime.handoffBlocker == nil)
    }

    @Test func shuttingDownReleasesWaitersAndCancelsDiscovery() async throws {
        let asked = Asked(), hold = ChildGate()
        let runtime = try runtime(asked: asked, hold: hold)
        defer { hold.open() }
        async let result = ask(runtime)
        try await eventually("lookup entered") { asked.all.count == 1 }
        runtime.shutdown()
        #expect(await result == .failure(.checking))
        #expect(asked.cancelled.isOpen)
        #expect(runtime.handoffBlocker == nil)
        #expect(await ask(runtime) == .failure(.checking))
        #expect(asked.all.count == 1)
    }

    @Test func aWaiterThatLeavesDoesNotTakeTheAnswerFromOneStillWaiting() async throws {
        let asked = Asked(), hold = ChildGate(), cancellation = ToolCallCancellation()
        let runtime = try runtime(inventory: .init(choices: [Self.choice(.kestrel)]), asked: asked, hold: hold)
        defer { hold.open(); runtime.shutdown() }
        async let first = ask(runtime, cancellation: cancellation)
        try await eventually("the first waiter") { runtime.lock.withLock { runtime.lookupWaiters == 1 } }
        async let second = ask(runtime)
        try await eventually("the second waiter") { runtime.lock.withLock { runtime.lookupWaiters == 2 } }
        cancellation.cancel()
        #expect(await first == .failure(.checking))
        #expect(runtime.lock.withLock { runtime.lookupWaiters == 1 } && runtime.handoffBlocker != nil, "one start still waits")
        #expect(!asked.cancelled.isOpen)
        async let third = ask(runtime)
        try await eventually("a new waiter can still join the shared flight") { runtime.lock.withLock { runtime.lookupWaiters == 2 } }
        hold.open()
        #expect(try await third.get().choice.engine == .kestrel)
        #expect(try await second.get().choice.engine == .kestrel)
        #expect(asked.all.count == 1 && runtime.handoffBlocker == nil)
    }

    // MARK: - A prompt nobody acknowledged

    @Test func aTurnThatFinishesBeforeItsPromptIsAcknowledgedCountsAsStarted() async throws {
        let runtime = try runtime(mode: "noack")
        defer { runtime.shutdown() }
        let id = try await start(runtime).get()
        let run = try only(runtime)
        try await settled(runtime, run)
        #expect(run.id == id && run.state == "complete" && run.output == "fixture done" && run.error == nil)
    }

    @Test(arguments: ["agent_start", "turn_start"])
    func acceptedTurnDoesNotNeedASecondAcknowledgement(_ frame: String) async throws {
        let runtime = try runtime(mode: frame, promptBound: 0.3)
        defer { runtime.shutdown() }
        let id = try await start(runtime).get()
        let run = try only(runtime)
        #expect(runtime.lock.withLock { run.id == id && run.state == "running" && !run.cancelled })
        runtime.cancel(run)
        try await settled(runtime, run)
        #expect(run.state == "stopped")
    }

    @Test func aWeakTurnSignalStillSettlesThePromptBeforeALateNegative() async throws {
        let runtime = try runtime(mode: "weak-negative", promptBound: 0.3)
        defer { runtime.shutdown() }
        let id = try await start(runtime).get()
        let run = try only(runtime)
        #expect(runtime.lock.withLock { run.id == id && run.state == "running" && !run.cancelled })
        #expect(run.output == "fixture weak")
        runtime.cancel(run)
        try await settled(runtime, run)
        #expect(run.state == "stopped")
    }

    @Test func cancellingAnUnacknowledgedPromptReportsTheStopNotUncertainty() async throws {
        // The helper ignores SIGTERM, so the prompt bound lapses while the stop is still escalating.
        let runtime = try runtime(mode: "defiant", promptBound: 0.3)
        defer { runtime.shutdown() }
        let cancellation = ToolCallCancellation()
        async let refused = start(runtime, cancellation: cancellation)
        try await eventually("the prompt in flight") {
            runtime.lock.withLock { runtime.runs.values.first?.launchPromptID != nil }
        }
        cancellation.cancel()
        let said = refusal(await refused)
        let run = try only(runtime)
        try await settled(runtime, run)
        #expect(said.contains("Cancelled") && !said.contains("unknown"))
        #expect(run.state == "stopped" && run.error == "Cancelled")
    }

    @Test func cancellingAHandshakeThatOutlivesItsBoundReportsTheStop() async throws {
        // get_state never answers, so the start bound lapses while the stop is still escalating
        // past the helper's own unanswered clear_queue and abort. Cancel once its waiter exists.
        let runtime = try runtime(mode: "hang", startBound: 0.3)
        defer { runtime.shutdown() }
        let cancellation = ToolCallCancellation()
        async let refused = start(runtime, cancellation: cancellation)
        try await eventually("get_state in flight") {
            runtime.lock.withLock { !(runtime.runs.values.first?.waiting.isEmpty ?? true) }
        }
        cancellation.cancel()
        let said = refusal(await refused)
        let run = try only(runtime)
        try await settled(runtime, run)
        #expect(said.contains("Cancelled") && !said.contains("didn't finish starting"))
        #expect(run.state == "stopped" && run.error == "Cancelled")
    }

    @Test func aPromptThatLapsesAfterItsParentWentAwayReportsTheShutdown() async throws {
        // shutdown() stops every run it collected, but a prompt already in flight when its parent
        // goes away without a stop reaching it must not read as abandoned either: flip the runtime
        // inactive exactly as that race leaves it, with the helper unstopped.
        let runtime = try runtime(mode: "mute", promptBound: 0.3)
        defer { runtime.shutdown() }
        async let refused = start(runtime)
        try await eventually("the prompt in flight") {
            runtime.lock.withLock { runtime.runs.values.first?.launchPromptID != nil }
        }
        runtime.lock.withLock { runtime.active = false }
        let said = refusal(await refused)
        let run = try only(runtime)
        #expect(said.contains("Parent session ended") && !said.contains("unknown"))
        runtime.cancel(run)
        try await settled(runtime, run)
        #expect(run.state == "stopped")
    }

    @Test func anUnacknowledgedPromptWithNoSignOfATurnIsStoppedAsUncertain() async throws {
        let runtime = try runtime(mode: "mute", promptBound: 0.3)
        defer { runtime.shutdown() }
        let said = refusal(await start(runtime))
        let run = try only(runtime)
        try await settled(runtime, run)
        #expect(said.localizedCaseInsensitiveContains("whether it began the task is unknown") && said.contains(run.sessionFile))
        #expect(!said.contains("before") || said.contains("before deciding"), "no claim that nothing ran")
        #expect(!said.lowercased().contains("retry") && !said.lowercased().contains("again"))
        #expect(run.state == "failed" && run.error == said && !run.live && run.uncertainty == .launch)
    }

    @Test func anErrorExitAfterPromptAcceptanceDoesNotClaimNoWork() async throws {
        let runtime = try runtime(mode: "error-no-tools")
        defer { runtime.shutdown() }
        let id = try await start(runtime).get()
        let run = try only(runtime)
        try await settled(runtime, run)
        let notice = runtime.noticeBody(run)
        #expect(run.id == id && run.state == "failed" && run.lastStop == "error")
        #expect(!notice.localizedCaseInsensitiveContains("failed before doing any work"))
        #expect(!notice.localizedCaseInsensitiveContains("starting it again") && !notice.localizedCaseInsensitiveContains("retry"))
    }

    // MARK: - A launch rejection held for turn evidence

    @Test func aFailureResponseBeforeItsTurnStillCountsAsStarted() async throws {
        let runtime = try runtime(mode: "reluctant")
        defer { runtime.shutdown() }
        let id = try await start(runtime).get()
        let run = try only(runtime)
        try await settled(runtime, run)
        #expect(run.id == id && run.state == "complete" && run.output == "fixture done" && run.error == nil)
        #expect(runtime.lock.withLock { run.launchRejection == nil }, "the turn overrode the held rejection")
    }

    @Test func unrelatedSteerRefusalDoesNotSettleLaunchButUntaggedTurnEvidenceDoes() async throws {
        let runtime = try runtime(mode: "reject-hang", promptBound: 1)
        defer { runtime.shutdown() }
        async let started = start(runtime)
        try await eventually("the launch refusal is held") {
            runtime.lock.withLock { runtime.runs.values.first?.launchRejection != nil }
        }
        let run = try only(runtime)
        let launchID = try #require(runtime.lock.withLock { run.launchPromptID })
        let steerID = UUID().uuidString.lowercased()
        let steerWaiter = HostChildren.CommandWaiter(ChildGate())
        runtime.lock.withLock { run.waiting[steerID] = steerWaiter; run.launchSteerOutcomes[steerID] = .pending }
        runtime.receive(run, ["type": "response", "id": steerID, "success": false, "error": "unrelated steer refusal"])
        #expect(runtime.lock.withLock {
            run.launchRejection?.description == "refused: fixture busy"
                && run.waiting[launchID]?.gate.isOpen == false
                && steerWaiter.result != nil
        }, "a steer response cannot replace or wake the launch waiter")
        runtime.receive(run, ["type": "agent_start"])
        let id = try await started.get()
        #expect(id == run.id && runtime.lock.withLock { run.launchRejection == nil })
        runtime.cancel(run)
        try await settled(runtime, run)
        #expect(run.state == "stopped")
    }

    @Test func acceptedSteerCannotClaimAnUntaggedTurnForARefusedLaunch() async throws {
        let runtime = try runtime(mode: "opening-refusal-steer", promptBound: 1)
        defer { runtime.shutdown() }
        async let started = start(runtime, ["task": "opening-refusal"])
        try await eventually("the initial refusal is held") {
            runtime.lock.withLock { runtime.runs.values.first?.launchRejection != nil }
        }
        let run = try only(runtime)
        #expect(try await steer(runtime, run, "accepted-steer").get() == ())
        runtime.receive(run, ["type": "agent_start"])
        #expect(runtime.lock.withLock {
            guard let id = run.launchPromptID, let waiter = run.waiting[id] else { return false }
            return waiter.result == nil && !waiter.gate.isOpen && run.launchRejection?.description == "opening prompt refused"
        }, "an untagged turn after an accepted steer must not resolve the launch")
        runtime.cancel(run)
        let result = await started
        if case .success = result { Issue.record("the untagged steer turn claimed the launch") }
        try await settled(runtime, run)
        #expect(run.state == "stopped")
    }

    @Test func acceptedSteerBeforeOpeningRefusalCannotClaimUntaggedLaunchEvidence() async throws {
        let runtime = try runtime(mode: "mute", promptBound: 0.3)
        defer { runtime.shutdown() }
        async let started = start(runtime, ["task": "fixture task"])
        try await eventually("the opening prompt is waiting") {
            runtime.lock.withLock {
                guard let run = runtime.runs.values.first, let id = run.launchPromptID else { return false }
                return run.waiting[id]?.result == nil
            }
        }
        let run = try only(runtime)
        let launchID = try #require(runtime.lock.withLock { run.launchPromptID })
        let steerID = UUID().uuidString.lowercased()
        let steerWaiter = HostChildren.CommandWaiter(ChildGate())
        runtime.lock.withLock { run.waiting[steerID] = steerWaiter; run.launchSteerOutcomes[steerID] = .pending }
        runtime.receive(run, ["type": "response", "id": steerID, "success": true])
        runtime.receive(run, ["type": "response", "id": launchID, "success": false, "error": "opening prompt refused"])
        runtime.receive(run, ["type": "agent_start"])
        #expect(runtime.lock.withLock {
            guard let waiter = run.waiting[launchID] else { return false }
            return waiter.result == nil && !waiter.gate.isOpen && run.launchRejection?.description == "opening prompt refused"
        }, "an accepted steer's untagged turn cannot replace the later opening refusal")
        let result = await started
        if case .success = result { Issue.record("the accepted steer's turn claimed the refused launch") }
        runtime.cancel(run)
        try await settled(runtime, run)
    }

    @Test func aSecondRejectedSteerCannotReleaseEvidenceOwnedByAnAcceptedSteer() async throws {
        let runtime = try runtime(mode: "mute", promptBound: 0.3)
        defer { runtime.shutdown() }
        async let started = start(runtime)
        try await eventually("the opening prompt is waiting") {
            runtime.lock.withLock {
                guard let run = runtime.runs.values.first, let id = run.launchPromptID else { return false }
                return run.waiting[id]?.result == nil
            }
        }
        let run = try only(runtime)
        let launchID = try #require(runtime.lock.withLock { run.launchPromptID })
        runtime.receive(run, ["type": "response", "id": launchID, "success": false, "error": "opening prompt refused"])
        let acceptedID = UUID().uuidString.lowercased()
        let acceptedWaiter = HostChildren.CommandWaiter(ChildGate())
        runtime.lock.withLock { run.waiting[acceptedID] = acceptedWaiter; run.launchSteerOutcomes[acceptedID] = .pending }
        runtime.receive(run, ["type": "response", "id": acceptedID, "success": true])
        let rejectedID = UUID().uuidString.lowercased()
        let rejectedWaiter = HostChildren.CommandWaiter(ChildGate())
        runtime.lock.withLock { run.waiting[rejectedID] = rejectedWaiter; run.launchSteerOutcomes[rejectedID] = .pending }
        runtime.receive(run, ["type": "agent_start"])
        runtime.receive(run, ["type": "response", "id": rejectedID, "success": false, "error": "second steer refused"])
        #expect(runtime.lock.withLock {
            guard let waiter = run.waiting[launchID] else { return false }
            return waiter.result == nil && !waiter.gate.isOpen && run.launchRejection?.description == "opening prompt refused"
        }, "a rejected steer cannot release untagged evidence after another steer was accepted")
        let result = await started
        if case .success = result { Issue.record("the rejected steer's response released the refused launch") }
        runtime.cancel(run)
        try await settled(runtime, run)
    }

    @Test func cancellingAHeldRejectionReportsTheStop() async throws {
        let runtime = try runtime(mode: "reject-hang", promptBound: 0.3)
        defer { runtime.shutdown() }
        let cancellation = ToolCallCancellation()
        async let refused = start(runtime, cancellation: cancellation)
        try await eventually("the held rejection") {
            runtime.lock.withLock { runtime.runs.values.first?.launchRejection != nil }
        }
        #expect(runtime.lock.withLock {
            guard let run = runtime.runs.values.first, let id = run.launchPromptID else { return false }
            return run.waiting[id]?.gate.isOpen == false
        }, "the waiter never wakes for the rejection itself")
        cancellation.cancel()
        let said = refusal(await refused)
        let run = try only(runtime)
        try await settled(runtime, run)
        #expect(said.contains("Cancelled") && !said.contains("refused"))
        #expect(run.state == "stopped" && run.error == "Cancelled")
        #expect(runtime.lock.withLock { run.launchRejection == nil }, "the stop took the held rejection with it")
    }

    @Test func aRejectionWithNoTurnStandsAsTheRefusal() async throws {
        let runtime = try runtime(mode: "refuse", promptBound: 0.3)
        defer { runtime.shutdown() }
        let said = refusal(await start(runtime))
        let run = try only(runtime)
        try await settled(runtime, run)
        #expect(said.contains("refused: fixture busy") && !said.contains("unknown"))
        #expect(run.state == "failed" && run.error == said)
        #expect(runtime.lock.withLock { run.launchRejection == nil }, "the bound delivered the held rejection")
    }

    @Test func aRejectionBeforeItsExitStandsOverTheExit() async throws {
        let runtime = try runtime(mode: "refuse-exit")
        defer { runtime.shutdown() }
        let said = refusal(await start(runtime))
        let run = try only(runtime)
        try await settled(runtime, run)
        #expect(said.contains("refused: fixture busy") && !said.contains("unknown"))
        #expect(run.state == "failed" && run.exitCode == 3 && run.error == said)
        #expect(runtime.lock.withLock { run.launchRejection == nil }, "the exit delivered the held rejection")
    }

    // MARK: - A helper that never starts

    @Test func aHelperThatExitsBeforeAcknowledgingItsPromptIsUncertain() async throws {
        let runtime = try runtime(mode: "die-on-prompt")
        defer { runtime.shutdown() }
        let said = refusal(await start(runtime))
        let run = try only(runtime)
        try await settled(runtime, run)
        #expect(said.contains("exited before acknowledging") && said.localizedCaseInsensitiveContains("whether it began the task is unknown"))
        #expect(said.contains("may have read or changed files") && said.contains(run.sessionFile))
        #expect(said.hasPrefix("The helper's start is uncertain"))
        #expect(said.utf8.count <= 2_048 && !said.contains("fixture: died on prompt"))
        #expect(!said.lowercased().contains("retry") && !said.contains("Nothing was started"))
        #expect(said.components(separatedBy: "exited before acknowledging").count == 2, "composed once, never wrapped twice")
        #expect(!runtime.noticeBody(run).contains("It failed before doing any work"), "uncertainty must not be contradicted by idle advice")
        #expect(runtime.lock.withLock { run.waiting.isEmpty }, "exit settles and removes waiters before publishing")
        #expect(run.state == "failed" && run.exitCode == 3 && run.error == said && !run.live)
    }

    @Test func aHelperThatDiesOnItsPromptNotifiesItsParentOnceWithTheWarning() async throws {
        let delivered = OSAllocatedUnfairLock(initialState: [String]())
        let runtime = try runtime(mode: "die-on-prompt", delivered: delivered)
        defer { runtime.shutdown() }
        runtime.parentWorking = false
        let said = refusal(await start(runtime))
        let run = try only(runtime)
        try await settled(runtime, run)
        try await eventually("the parent notice") {
            runtime.lock.withLock { runtime.pending.isEmpty } && delivered.withLock { $0.count == 1 }
        }
        runtime.shutdown()
        let sent = delivered.withLock { $0 }
        #expect(sent.count == 1, "one notice, never a second or a rewrite")
        let notice = try #require(sent.first)
        #expect(notice.contains("failed") && notice.contains("whether it began the task is unknown"))
        #expect(notice.contains("may have read or changed files") && notice.contains(run.sessionFile))
        #expect(notice.contains(said) && run.error == said, "notice, record and caller agree")
    }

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
        #expect(failure.description.contains("exited before clean settlement (3)") && !failure.description.contains("not signed in"))
        #expect(run.state == "failed" && run.exitCode == 3 && run.endedAt != nil && !run.live)
    }

    @Test func anInterruptedResumeAnswerWarnsWithoutPromptingForTheAnswerAgain() async throws {
        let delivered = OSAllocatedUnfairLock(initialState: [String]())
        let runtime = try runtime(mode: "die-on-resume", delivered: delivered)
        defer { runtime.shutdown() }
        let id = try await start(runtime).get()
        let run = try only(runtime)
        #expect(id == run.id)
        try await settled(runtime, run)
        let transcript = run.dir.appendingPathComponent("session.harness-session")
        try Data().write(to: transcript)
        runtime.lock.withLock {
            run.needsReply = true; run.questionID = "fixture-question"; run.questionText = "Choose one"
            run.questionNotified = true; run.state = "complete"; run.settled = true
        }
        runtime.parentWorking = false
        let result = await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                do {
                    _ = try runtime.resume(run, "the answer", cancellation: nil, question: "fixture-question", expected: run.closed)
                    continuation.resume(returning: Result<Void, HostChildren.Failure>.success(()))
                } catch let failure as HostChildren.Failure {
                    continuation.resume(returning: .failure(failure))
                } catch {
                    continuation.resume(returning: .failure(HostChildren.Failure(String(describing: error))))
                }
            }
        }
        let said: String
        switch result {
        case .success: Issue.record("the interrupted answer was accepted"); return
        case .failure(let failure): said = failure.description
        }
        #expect(said.contains("answer may have been consumed"), "resume returned: \(said)")
        try await settled(runtime, run)
        try await eventually("the one parent warning") { delivered.withLock { $0.count == 1 } }
        #expect(said.contains("answer may have been consumed") && said.contains("before sending it again"))
        #expect(run.error == said && !run.needsReply && run.questionID == nil)
        #expect(delivered.withLock { $0.count == 1 && $0[0].contains(said) })
    }

    @Test func aResumeRejectionFollowedByItsTurnEvidenceMeansTheAnswerWasConsumed() async throws {
        let delivered = OSAllocatedUnfairLock(initialState: [String]())
        let runtime = try runtime(mode: "resume-negative-then-start", promptBound: 0.5, delivered: delivered)
        defer { runtime.shutdown() }
        let id = try await start(runtime).get()
        let run = try only(runtime)
        #expect(id == run.id)
        try await settled(runtime, run)
        try Data().write(to: run.dir.appendingPathComponent("session.harness-session"))
        runtime.lock.withLock {
            run.needsReply = true; run.questionID = "fixture-question"; run.questionText = "Choose one"
            run.questionNotified = true; run.state = "complete"; run.settled = true
        }
        delivered.withLock { $0.removeAll() }
        runtime.parentWorking = false
        let result: Result<Void, HostChildren.Failure> = await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                do {
                    _ = try runtime.resume(run, "the answer", cancellation: nil, question: "fixture-question", expected: run.closed)
                    continuation.resume(returning: Result<Void, HostChildren.Failure>.success(()))
                } catch let failure as HostChildren.Failure {
                    continuation.resume(returning: .failure(failure))
                } catch {
                    continuation.resume(returning: .failure(HostChildren.Failure(String(describing: error))))
                }
            }
        }
        if case .failure(let failure) = result { Issue.record("matching turn evidence did not reconcile the refusal: \(failure)") }
        try await settled(runtime, run)
        try await eventually("one final notice", timeout: .seconds(2)) { delivered.withLock { $0.count == 1 } }
        #expect(!run.needsReply && run.questionID == nil && run.error == nil)
        #expect(delivered.withLock { $0.count == 1 && !$0[0].localizedCaseInsensitiveContains("answer it again") })
    }

    @Test func aResumeRejectionWithoutTurnEvidenceRemainsARejection() async throws {
        let runtime = try runtime(mode: "resume-negative-no-evidence", promptBound: 0.25)
        defer { runtime.shutdown() }
        _ = try await start(runtime).get()
        let run = try only(runtime)
        try await settled(runtime, run)
        try Data().write(to: run.dir.appendingPathComponent("session.harness-session"))
        runtime.lock.withLock {
            run.needsReply = true; run.questionID = "fixture-question"; run.questionText = "Choose one"
            run.questionNotified = true; run.state = "complete"; run.settled = true
        }
        let result: Result<Void, HostChildren.Failure> = await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                do {
                    _ = try runtime.resume(run, "the answer", cancellation: nil, question: "fixture-question", expected: run.closed)
                    continuation.resume(returning: Result<Void, HostChildren.Failure>.success(()))
                } catch let failure as HostChildren.Failure {
                    continuation.resume(returning: .failure(failure))
                } catch {
                    continuation.resume(returning: .failure(HostChildren.Failure(String(describing: error))))
                }
            }
        }
        guard case .failure(let failure) = result else {
            Issue.record("the true rejection was accepted")
            return
        }
        try await settled(runtime, run)
        #expect(failure.description == "resume prompt refused")
        #expect(run.needsReply && run.questionID == "fixture-question")
    }

    @Test func cancellingAnInFlightResumeAnswerStillWarnsItMayHaveBeenConsumed() async throws {
        let delivered = OSAllocatedUnfairLock(initialState: [String]())
        let runtime = try runtime(mode: "mute-resume", delivered: delivered)
        defer { runtime.shutdown() }
        let id = try await start(runtime).get()
        let run = try only(runtime)
        #expect(id == run.id)
        try await settled(runtime, run)
        let transcript = run.dir.appendingPathComponent("session.harness-session")
        try Data().write(to: transcript)
        runtime.lock.withLock {
            run.needsReply = true; run.questionID = "fixture-question"; run.questionText = "Choose one"
            run.questionNotified = true; run.state = "complete"; run.settled = true
        }
        runtime.parentWorking = false
        let outcome = OSAllocatedUnfairLock(initialState: [String]())
        Thread.detachNewThread {
            do {
                _ = try runtime.resume(run, "the answer", cancellation: nil, question: "fixture-question", expected: run.closed)
                outcome.withLock { $0 = ["accepted"] }
            } catch {
                outcome.withLock { $0 = ["failed", String(describing: error)] }
            }
        }
        defer { runtime.cancel(run) }
        let waiting = run.dir.appendingPathComponent("resume-waiting")
        do {
            try await eventually("the child receives the answer", timeout: .seconds(2)) {
                FileManager.default.fileExists(atPath: waiting.path)
            }
        } catch {
            let state = runtime.lock.withLock {
                "state=\(run.state), process=\(run.process != nil), resumePrompt=\(run.resumePrompt?.command ?? "nil"), error=\(run.error ?? "nil")"
            }
            Issue.record("resume prompt didn't reach the fixture (\(state))")
            runtime.cancel(run)
            try await eventually("resume call returns after Stop") { !outcome.withLock { $0.isEmpty } }
            return
        }
        runtime.cancel(run)
        try await eventually("resume call returns after Stop") { !outcome.withLock { $0.isEmpty } }
        let result = outcome.withLock { $0 }
        guard result.first == "failed", result.count > 1 else {
            Issue.record("the interrupted answer was accepted")
            return
        }
        let said = result[1]
        try await settled(runtime, run)
        try await eventually("the one parent warning") { delivered.withLock { $0.count == 1 } }
        #expect(said.contains("answer may have been consumed") && said.contains("before sending it again"))
        #expect(run.state == "stopped" && run.error == said && !run.needsReply && run.questionID == nil)
        #expect(delivered.withLock { $0.count == 1 && $0[0].contains(said) })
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
