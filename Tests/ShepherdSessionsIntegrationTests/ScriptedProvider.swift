import Foundation
import ShepherdTestSupport
import Testing

/// `engine-provider.mjs` listening on the loopback: closing `input` ends it.
struct ScriptedProvider {
    let process: Process
    let input: Pipe
    let port: Int

    static func start(node: URL, repository: URL, directory: URL) async throws -> ScriptedProvider {
        let process = Process()
        process.executableURL = node
        process.arguments = [repository.appendingPathComponent("Tests/Extensions/engine-provider.mjs").path]
        process.currentDirectoryURL = directory
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        return ScriptedProvider(process: process, input: input, port: try await readPort(from: output.fileHandleForReading))
    }

    /// The provider's `{"port":N}` first line.
    private static func readPort(from handle: FileHandle) async throws -> Int {
        let line = Locked(Data())
        handle.readabilityHandler = { handle in
            let chunk = handle.availableData
            line.withValue { $0.append(chunk) }
            if chunk.isEmpty { handle.readabilityHandler = nil }
        }
        defer { handle.readabilityHandler = nil }
        var port: Int?
        try await eventually("the scripted provider to listen") {
            let data = line.current
            guard let newline = data.firstIndex(of: UInt8(ascii: "\n")),
                  let object = try? JSONSerialization.jsonObject(with: data[..<newline]) as? [String: Any] else { return false }
            port = object["port"] as? Int
            return port != nil
        }
        return try #require(port)
    }
}
