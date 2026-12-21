import Foundation
import KestrelRPC
import ShepherdKestrelBridge

enum Accounts {
    private static func request() -> KestrelBridge.Request? {
        guard let line = readLine() else { return nil }
        return try? JSONDecoder().decode(KestrelBridge.Request.self, from: Data(line.utf8))
    }

    private static func send(_ reply: KestrelBridge.Reply) {
        do { try FileHandle.standardOutput.write(contentsOf: KestrelBridge.line(reply)) }
        catch { exit(74) }
    }

    static func run() async {
        guard let operation = request() else { exit(64) }
        let (stream, callback) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let task = Task {
            let open: @MainActor @Sendable (URL) -> Bool = { url in
                guard url.scheme == "https", !Task.isCancelled else { return false }
                send(.browser(url))
                return true
            }
            do {
                switch operation {
                case .status("openai"): send(.success(try await KestrelAccounts.chatGPTEmail()))
                case .status("gemini"): send(.success(try await KestrelAccounts.googleCloudEmail()))
                case .signIn("openai"):
                    _ = try await KestrelAccounts.signInChatGPT(openBrowser: open, callback: stream)
                    send(.success(nil))
                case .signIn("gemini"):
                    _ = try await KestrelAccounts.signInGoogleCloud(openBrowser: open)
                    send(.success(nil))
                case .signOut("openai"):
                    try await KestrelAccounts.signOutChatGPT()
                    send(.success(nil))
                case .signOut("gemini"):
                    try await KestrelAccounts.signOutGoogleCloud()
                    send(.success(nil))
                case let .validate(provider, key):
                    try await KestrelAccounts.validateKey(key, provider: provider)
                    send(.success(nil))
                default: exit(64)
                }
            } catch {
                send(.failure((error as? KestrelRPC.KestrelAccountError)?.message ?? "Couldn’t complete the account change."))
            }
        }
        if case .signIn = operation {
            // Closing the parent's write end cancels the sign-in, including gcloud's listener.
            DispatchQueue.global().async {
                while case let .callback(answer) = request() { callback.yield(answer) }
                task.cancel()
                callback.finish()
            }
        }
        await task.value
    }
}
