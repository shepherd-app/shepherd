import SwiftUI
import ShepherdApp

// Entry-point shim: delegates to `ShepherdMacApp.main()` so SwiftUI owns the
// App instance (required for @NSApplicationDelegateAdaptor / @State to
// be lifecycle-managed; forwarding `body` from a hand-made instance is not).
// `--host` runs the headless session host instead, with no UI; `capture …` is the command an
// agent runs on a screen capture's recording, before anything of the app starts; `--kestrel-rpc` serves one
// Kestrel thread on stdio (`ShepherdKestrel`).
@main
struct ShepherdLauncher {
    @MainActor
    static func main() {
        if ShepherdHost.checkRequested { exit(EXIT_SUCCESS) }
        if ShepherdCaptureCommand.requested { ShepherdCaptureCommand.main() }
        if ShepherdClaude.requested { ShepherdClaude.main() }
        if ShepherdKestrel.requested { ShepherdKestrel.main() }
        if CommandLine.arguments.dropFirst() == ["--muse-rpc"] { ShepherdMuse.main() }
        if CommandLine.arguments.dropFirst() == ["--codex-rpc"] { ShepherdCodex.main() }
        if CommandLine.arguments.dropFirst() == ["--antigravity-rpc"] { ShepherdAntigravity.main() }
        if ShepherdToolServer.requested { ShepherdToolServer.main() }
        if ShepherdToolHook.requested { ShepherdToolHook.main() }
        if ThreadMCP.requested { ThreadMCP.main() }
        if MCPBridge.requested { MCPBridge.main() }
        #if DEBUG
        if CommandLine.arguments.dropFirst() == ["--validate-scroll-stability"] { ThreadScrollValidation.main() }
        #endif
        if CommandLine.arguments.dropFirst().contains(ShepherdHost.argument) { ShepherdHost.main() }
        if ShepherdFleetWhere.requested { ShepherdFleetWhere.main() }
        if ShepherdLoopCommand.requested { ShepherdLoopCommand.main() }
        ShepherdMacApp.main()
    }
}
