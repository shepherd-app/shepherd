import Foundation
import Testing
@testable import ShepherdSessions
import ShepherdTestSupport

/// The host's profile reader (`ChildProfiles`, which serves a Kestrel thread's helpers) reads every profile as pi's runtime
/// (`shepherd-children-config.ts`) does: the same fields, defaults and refusals, and the same seeded files. Both run on the
/// same files here, pi's with the staged engine's node.
@Suite("Subagent profiles read the same on every harness",
       .enabled(if: StagedPiEngine.found != nil, "stage the engine: python3 scripts/pi_engine.py stage"))
struct ChildProfilesParityTests {
    static let profiles: [String] = [
        "---\nname: scout\ndescription: Look around\ntools: [read, grep]\n---\nFind things.\n",
        "---\nname: fixer\ndescription: Fix it\nmodel: kestrel:fixture/fixture\nthinking: false\ndefaultContext: fork\n---\nFix.\n",
        "---\nname: delegate\ndescription: Hand off\nsystemPromptMode: append\n---\nDo it.\n",
        "---\npackage: acme\nname: lint\ndescription: Lint\ntools: read, bash, design_read, mystery_tool\nskills: [swift]\naliases: [l]\n---\nLint.\n",
        "---\nname: bad\ndescription: Bad\ncolour: blue\n---\nx\n",
        "---\nname: nodesc\n---\nx\n",
        "---\nname: think\ndescription: d\nthinking: enormous\n---\nx\n",
        "---\nname: ctx\ndescription: d\ncontext: sideways\n---\nx\n",
        "---\nname: inherit\ndescription: d\ntools: inherit\n---\nx\n",
        "---\nname: empty\ndescription: d\n---\n   \n",
        "---\nname: flag\ndescription: d\ndisabled: yes please\n---\nx\n",
        "---\nname: \"quoted: name\"\ndescription: 'single quoted'\ninheritProjectContext: true\ninheritSkills: false\n---\nx\n",
    ]

    /// What each reader makes of a profile, in the same words.
    static func summary(_ object: [String: Any]) -> String {
        let keys = ["name", "error", "model", "thinking", "context", "systemPromptMode", "inheritProjectContext", "inheritSkills", "tools", "skills",
                    "aliases", "disabled", "unavailableTools"]
        var picked: [String: Any] = [:]
        for key in keys { if let value = object[key], !(value is NSNull) { picked[key] = value } }
        return String(decoding: try! JSONSerialization.data(withJSONObject: picked, options: [.sortedKeys]), as: UTF8.self)
    }

    @Test func eachProfileReadsTheSameAsPisAndTheSeededFilesMatch() throws {
        let staged = try #require(StagedPiEngine.found)
        let directory = try makeScratchDirectory("profiles")
        var files: [String] = []
        for (index, text) in Self.profiles.enumerated() {
            let file = directory.appendingPathComponent("p\(index).md")
            try text.write(to: file, atomically: true, encoding: .utf8)
            files.append(file.path)
        }
        let module = directory.appendingPathComponent("shepherd-children-config.ts")
        try ChildrenExtension.configSource.write(to: module, atomically: true, encoding: .utf8)
        let script = #"""
            import fs from 'node:fs'; import path from 'node:path'; import {createRequire} from 'node:module';
            const q = JSON.parse(fs.readFileSync(0, 'utf8'));
            const require = createRequire(path.join(q.package, 'package.json'));
            const {createJiti} = require('jiti');
            const bundled = path.join(q.package, 'dist/bundle/index.js');
            const sdk = fs.existsSync(bundled) ? bundled : path.join(q.package, 'dist/index.js');
            const jiti = createJiti(import.meta.url, {moduleCache:false, alias:{'@earendil-works/pi-coding-agent':sdk}});
            const config = await jiti.import(q.module);
            const read = q.files.map((file) => {
              const text = fs.readFileSync(file, 'utf8');
              try { const p = config.parseChildAgent(text, file); const u = config.unavailableTools(p); return {...p, unavailableTools: u.length ? u : undefined}; }
              catch (e) { return config.childAgentError(text, file, e); }
            });
            console.log(JSON.stringify({read, defaults: config.childAgentDefaults}));
            """#
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = staged.node
        process.arguments = ["--input-type=module", "-e", script]
        process.currentDirectoryURL = directory
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        input.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: ["package": staged.package.path, "module": module.path, "files": files]))
        try input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let answer = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let pis = try #require(answer["read"] as? [[String: Any]])

        for (index, file) in files.enumerated() {
            let text = try String(contentsOfFile: file, encoding: .utf8)
            let ours: [String: Any]
            do {
                var profile = try ChildProfiles.parse(text, file: file).json
                profile["error"] = nil
                ours = profile
            } catch {
                ours = ChildProfiles.failed(text, file: file, error: error).json
            }
            #expect(Self.summary(ours) == Self.summary(pis[index]), "profile \(index): \(Self.profiles[index])")
        }
        let seeded = try #require(answer["defaults"] as? [String: String])
        #expect(ChildProfiles.defaultFiles == seeded)
    }
}
