import Foundation

/// A Kestrel process delegates only its selected Pi image reader. Pi resolves the account,
/// checks image support and completes the request. No sign-in material crosses the bridge.
public enum PiVision {
    static let commandKey = "SHEPHERD_PI_VISION_COMMAND"

    static func command(pi: PiSetup) -> String? {
        guard let script = try? PiSignInScript.install(in: pi.home, name: "shepherd-pi-vision.mjs"),
              let line = PiLaunch.loopMCP(home: pi.files, script: script.path),
              let data = try? JSONEncoder().encode(line.argv) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    public static func describe(_ model: String, _ system: String, _ prompt: String, _ data: String, _ mime: String) async -> String? {
        let env = ProcessInfo.processInfo.environment
        guard env["SHEPHERD_VISION_MODELS"] == "pi:\(model)",
              env["SHEPHERD_HARNESSES"]?.split(separator: ",").contains("pi") == true,
              let command = env[commandKey], let argv = try? JSONDecoder().decode([String].self, from: Data(command.utf8)), !argv.isEmpty,
              let input = try? JSONEncoder().encode(["model": model, "system": system, "prompt": prompt, "data": data, "mimeType": mime]) else { return nil }
        let environment = env.filter { !$0.key.hasPrefix("SHEPHERD_") && !$0.key.hasPrefix("HARNESS_") }
        guard let result = try? BoundedCommand.run(argv, environment: environment, input: input, timeout: 58, outputLimit: 128 << 10),
              result.status == 0 else { return nil }
        return try? JSONDecoder().decode(String.self, from: result.output)
    }
}
