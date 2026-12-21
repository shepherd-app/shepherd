import CryptoKit
import Foundation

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
        let identity = home.standardizedFileURL.resolvingSymlinksInPath().path
        let digest = Data(SHA256.hash(data: Data(identity.utf8))).base64EncodedString()
        return "com.bailycase.shepherd.dev.\(digest).kestrel"
    }

    package static func isolatedEnvironment(_ environment: [String: String], home: URL) -> [String: String] {
        var result = environment.filter { key, _ in
            // Gemini still needs the project id, which isn't an account credential.
            if key == "GOOGLE_CLOUD_PROJECT" { return true }
            return !["CLOUDSDK_", "GOOGLE_", "KESTREL_", "HARNESS_", "OPENAI_", "ANTHROPIC_", "DEEPSEEK_", "KIMI_", "GEMINI_"]
                .contains(where: key.hasPrefix)
        }
        let path = home.appendingPathComponent("account-home", isDirectory: true).path
        result["HOME"] = path
        result["CFFIXED_USER_HOME"] = path
        return result
    }
}
