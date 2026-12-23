import CryptoKit
import Foundation
import ShepherdSessions

/// Private, one operation per subprocess. Requests and replies are newline-delimited JSON, never argv.
package enum KestrelBridge {
    package static let accountArgument = "--shepherd-account"
    package static let homeKey = "SHEPHERD_KESTREL_HOME"

    package enum Request: Codable, Sendable {
        case status(String), signIn(String), signOut(String), validate(String, key: String), callback(String)
    }
    package enum Reply: Codable, Sendable {
        case browser(URL), success(String?), failure(String)
    }

    package static func line(_ value: some Encodable) throws -> Data {
        try JSONEncoder().encode(value) + Data([10])
    }

    /// Keep separate Dev support roots (including disposable fixtures) separate in the login Keychain too.
    package static func service(home: URL) -> String {
        // The host opens the store before the helper creates kestrel/. Foundation won't
        // resolve a symlinked support root through a missing leaf on that first launch.
        let directory = home.standardizedFileURL
        let identity = directory.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(directory.lastPathComponent, isDirectory: true).path
        let digest = Data(SHA256.hash(data: Data(identity.utf8))).base64EncodedString()
        return "com.bailycase.shepherd.dev.\(digest).kestrel"
    }

    /// Only the named Kestrel reader may add a second account. Pi resolves its own credentials.
    package static func keyProviders(arguments: [String], visionModel: String?) -> Set<String> {
        let known: Set<String> = ["anthropic", "deepseek", "kimi", "openai-api", "opencode-go"]
        if arguments == ["--list-models"] { return known }
        guard let index = arguments.firstIndex(of: "--provider"), index + 1 < arguments.count,
              !arguments.contains("--base-url"), !arguments.contains("--api-key") else { return [] }
        var providers: Set<String> = [arguments[index + 1]]
        if let visionModel, visionModel.hasPrefix("kestrel:"),
           let reader = try? KestrelLaunch.model(String(visionModel.dropFirst("kestrel:".count))) {
            providers.insert(reader.provider)
        }
        return providers.intersection(known)
    }

    package static func isolatedEnvironment(_ environment: [String: String], home: URL) -> [String: String] {
        var result = environment.filter { key, _ in
            // Gemini still needs the project id, which isn't an account credential.
            if key == "GOOGLE_CLOUD_PROJECT" { return true }
            return !["CLOUDSDK_", "GOOGLE_", "KESTREL_", "HARNESS_", "OPENAI_", "ANTHROPIC_", "DEEPSEEK_", "KIMI_", "OPENCODE_", "GEMINI_", "XDG_"]
                .contains(where: key.hasPrefix)
        }
        let path = home.appendingPathComponent("account-home", isDirectory: true).path
        result["HOME"] = path
        result["CFFIXED_USER_HOME"] = path
        return result
    }
}
