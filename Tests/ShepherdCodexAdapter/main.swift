import Foundation
#if DEBUG
@testable import ShepherdSessions
#else
import ShepherdSessions
#endif

// The Codex adapter on its own, for the integration tests: the app serves it from its own executable
// (`Shepherd --codex-rpc`), which a test process has none of. It runs the stub in place of OpenAI's signed binary, so
// only the signature check is left out, and only in a debug build.
if ShepherdToolServer.requested { ShepherdToolServer.main() }
if ShepherdToolHook.requested { ShepherdToolHook.main() }
#if DEBUG
do {
    if CommandLine.arguments.dropFirst().first == "--muse-rpc" {
        // The MSP fixture owns its binary and home. Never resolve an account in this test executable.
        try MuseAdapter.run(environment: ProcessInfo.processInfo.environment)
    } else {
        try CodexAdapter.run(environment: ProcessInfo.processInfo.environment, verify: { _ in })
    }
    exit(0)
} catch {
    FileHandle.standardError.write(Data(((error as? LocalizedError)?.errorDescription ?? "Codex failed.").appending("\n").utf8))
    exit(69)
}
#else
exit(64)
#endif
