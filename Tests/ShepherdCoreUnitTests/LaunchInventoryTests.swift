import Testing
import ShepherdCore

struct LaunchInventoryTests {
    let model = "acme/vendor/model:free"
    var pi: LaunchInventory.Choice { .init(engine: .pi, model: model, levels: [.off, .low]) }
    var local: LaunchInventory.Choice { .init(engine: .kestrel, model: model, levels: [.off, .high]) }

    @Test func legacyAndNewIdentifiers() throws {
        #expect(AgentEngine.parse(model).engine == .pi)
        #expect(AgentEngine.parseLaunch(model).engine == nil)
        #expect(AgentEngine.parseLaunch(pi.qualified).engine == .pi)
        let inventory = LaunchInventory(choices: [local, pi])
        #expect(try inventory.resolve(pi.qualified, parent: .kestrel).choice == pi)
        #expect(try inventory.resolve(model, engine: .pi).choice == pi)
        #expect(throws: LaunchInventory.Problem.conflictingHarness) { try inventory.resolve(pi.qualified, engine: .kestrel) }
        #expect(throws: LaunchInventory.Problem.unknownHarness) { try inventory.resolve("future:" + model) }
    }

    @Test func noOrderOrProviderFallback() throws {
        for rows in [[local, pi], [pi, local]] {
            let inventory = LaunchInventory(choices: rows)
            #expect(throws: LaunchInventory.Problem.ambiguous) { try inventory.resolve(model, parent: .codex) }
            #expect(try inventory.resolve(model, parent: .kestrel).choice == local)
            #expect(try inventory.resolve(model, preference: .pi, parent: .kestrel).choice == pi)
            #expect(throws: LaunchInventory.Problem.unsupportedThinking) { try inventory.resolve(model, thinking: .high, preference: .pi) }
            #expect(throws: LaunchInventory.Problem.unsupportedThinking) { try inventory.resolve(model, thinking: .high, parent: .pi) }
            #expect(throws: LaunchInventory.Problem.ambiguous) { try inventory.resolve(model, thinking: .high) }
            #expect(try inventory.resolve(pi.qualified, preference: .kestrel).choice == pi)
            #expect(throws: LaunchInventory.Problem.unsupportedThinking) { try inventory.resolve(pi.qualified, thinking: .high) }
            for id in ["other/vendor/model:free", "acme/another"] {
                #expect(throws: LaunchInventory.Problem.unavailable) { try inventory.resolve(id, parent: .pi) }
            }
            for id in [nil, "", "bare", "acme/", "/id", ":acme/id", "pi:pi:acme/id"] {
                #expect(throws: LaunchInventory.Problem.invalidModel) { try inventory.resolve(id, engine: .pi) }
            }
        }
    }

    @Test func preferenceNeverFallsBackToAnotherAccount() throws {
        let id = "openai/gpt-a"
        let ready = LaunchInventory.Choice(engine: .pi, model: id, levels: [.high])
        for problem in [LaunchInventory.Problem.noModels, .disabled, .notInstalled, .checking, .incompatible] {
            let inventory = LaunchInventory(choices: [ready], problems: [.codex: problem])
            #expect(throws: problem) { try inventory.resolve(id, preference: .codex, parent: .pi) }
        }
        let unknown = LaunchInventory.Choice(engine: .codex, model: id, levels: nil)
        let inventory = LaunchInventory(choices: [ready, unknown])
        #expect(throws: LaunchInventory.Problem.unknownThinking) { try inventory.resolve(id, thinking: .high, preference: .codex) }
        let resolved = try inventory.resolve(id, preference: .codex)
        #expect(resolved.choice == unknown && resolved.thinking == nil)
    }

    @Test func unavailableOrUncertain() throws {
        let disabled = LaunchInventory(choices: [pi, local], problems: [.pi: .disabled])
        #expect(disabled.choices == [local])
        #expect(try disabled.resolve(model).choice == local)
        #expect(throws: LaunchInventory.Problem.disabled) { try disabled.resolve(pi.qualified) }
        let pending = LaunchInventory(choices: [local], problems: [.pi: .checking])
        #expect(throws: LaunchInventory.Problem.checking) { try pending.resolve(model) }
        #expect(try pending.resolve(local.qualified).choice == local)
        #expect(throws: LaunchInventory.Problem.unavailable) { try LaunchInventory(choices: []).resolve(model) }
    }
}
