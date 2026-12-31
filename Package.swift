// swift-tools-version: 6.2
import PackageDescription

let managedEngines = Context.environment["SHEPHERD_MANAGED_ENGINES"] == "1"
let engineSettings: [SwiftSetting] = managedEngines ? [.define("SHEPHERD_MANAGED_ENGINES")] : []
let kestrelRPC = Target.Dependency.product(name: "KestrelRPC", package: "kestrel")

let package = Package(
    name: "Shepherd",
    platforms: [.macOS("26.0"), .iOS("27.0")],
    products: [
        .library(name: "ShepherdCore", targets: ["ShepherdCore"]),
        .library(name: "ShepherdProtocol", targets: ["ShepherdProtocol"]),
        .library(name: "ShepherdRemote", targets: ["ShepherdRemote"]),
        .library(name: "ShepherdSidebar", targets: ["ShepherdSidebar"]),
        .library(name: "ShepherdViews", targets: ["ShepherdViews"]),
        .library(name: "ShepherdSessions", targets: ["ShepherdSessions"]),
        .library(name: "TerminalSurfaceKit", targets: ["TerminalSurfaceKit"]),
        .library(name: "DesignSurfaceKit", targets: ["DesignSurfaceKit"]),
        .library(name: "ShepherdSpeech", targets: ["ShepherdSpeech"]),
        .library(name: "ShepherdApp", targets: ["ShepherdApp"]),
        .executable(name: "shepherd-cli", targets: ["shepherd-cli"]),
    ],
    dependencies: [
        .package(path: "Vendor/libghostty-spm"),
        // Shepherd Design, the design system: its own package (see Packages/ShepherdUI).
        .package(path: "Packages/ShepherdUI"),
        .package(url: "https://github.com/migueldeicaza/SwiftTerm", from: "1.18.0"),
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.0"),
        .package(path: "Vendor/Sentry"),
        // Pinned by commit: upstream no longer has the 0.25.0 tag this was resolved from.
        .package(url: "https://github.com/tree-sitter/swift-tree-sitter", revision: "08ef81eb8620617b55b08868126707ad72bf754f"),
        .package(url: "https://github.com/alex-pinkus/tree-sitter-swift", exact: "0.7.3-with-generated-files"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-python", exact: "0.23.6"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-go", exact: "0.25.0"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-rust", exact: "0.24.2"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-javascript", exact: "0.23.1"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-typescript", exact: "0.23.2"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-c", exact: "0.24.2"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-cpp", exact: "0.23.4"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-bash", exact: "0.25.1"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-ruby", exact: "0.23.1"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-json", exact: "0.24.8"),
        // Dictation's on-device Parakeet speech to text (Apache-2.0). Speech recognition only: no TTS, diarizer or
        // text-normalization engine (`traits: []`), so none of those are compiled or linked.
        .package(url: "https://github.com/FluidInference/FluidAudio", exact: "0.18.5", traits: []),
        // Kestrel, the Swift agent harness a thread can run on instead of pi (Settings ▸ Experiments ▸ Kestrel engine).
        .package(url: "https://github.com/bailycase/kestrel", exact: "0.1.22"),
    ],
    targets: [
        .target(name: "ShepherdCore"),
        .target(name: "ShepherdProtocol", dependencies: ["ShepherdCore"]),
        // Remote client (TCP NDJSON to a Shepherd host) + logging.
        .target(
            name: "ShepherdRemote",
            dependencies: ["ShepherdCore", "ShepherdProtocol"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // The sidebar's lists as plain values (groups, rows, sent nesting, pins), derived the same way for the Mac and the
        // iPhone and iPad from each host's state. Imports ShepherdUI for the row's own value types only.
        .target(
            name: "ShepherdSidebar",
            dependencies: ["ShepherdCore", "ShepherdProtocol", "ShepherdRemote", .product(name: "ShepherdUI", package: "ShepherdUI")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // SwiftUI views the Mac app and the iPhone and iPad client both draw from the app's models (ShepherdUI knows none of them).
        .target(
            name: "ShepherdViews",
            dependencies: ["ShepherdCore", "ShepherdProtocol", "ShepherdRemote", .product(name: "ShepherdUI", package: "ShepherdUI")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // The pty child side (fork → exec) in C: nothing in Swift may run between fork and exec.
        .target(name: "ShepherdPTYSpawn"),
        .target(
            name: "ShepherdSessions",
            dependencies: [
                "ShepherdCore", "ShepherdProtocol", "ShepherdRemote", "ShepherdPTYSpawn",
                .product(name: "SwiftTerm", package: "SwiftTerm"),
            ],
            // Process the files, not the directory symlink: Swift 6.3 copies that link verbatim.
            // SwiftPM flattens these resources; duplicate filenames fail the build.
            resources: [.process("Extensions")],
            swiftSettings: [.swiftLanguageMode(.v5)] + engineSettings
        ),
        .target(
            name: "TerminalSurfaceKit",
            dependencies: [
                .product(name: "GhosttyTerminal", package: "libghostty-spm")
            ],
            exclude: ["NOTES.md"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // The Design tool's board renderer: a sandboxed WKWebView per board, the
        // shepherd-design:// scheme, and Shepherd's own board runtime.
        .target(
            name: "DesignSurfaceKit",
            dependencies: ["ShepherdCore", "ShepherdProtocol"],
            // Copied by name, never as a folder called Resources: a flat bundle holding one reads
            // as the bundle's resource folder itself, and every lookup under it misses.
            resources: [
                .copy("Resources/react"),
                .copy("Resources/shepherd-dc-runtime.js"),
                .copy("Resources/shepherd-dc-bridge.js"),
            ]
        ),
        // Speech to text on this device, for the Mac app and the iPhone and iPad client: Apple's SpeechAnalyzer and
        // Parakeet (FluidAudio), dictation's settings, model download and its pure rules. Nothing it hears leaves the device.
        .target(
            name: "ShepherdSpeech",
            dependencies: ["ShepherdProtocol", .product(name: "FluidAudio", package: "FluidAudio")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "ShepherdApp",
            dependencies: [
                "ShepherdCore", "ShepherdProtocol", "ShepherdSessions", "ShepherdSidebar", "ShepherdViews", "TerminalSurfaceKit", "DesignSurfaceKit", "ShepherdSpeech",
                .product(name: "ShepherdUI", package: "ShepherdUI"),
                .product(name: "Sparkle", package: "Sparkle"),
                .product(name: "Sentry", package: "Sentry"),
                .product(name: "SwiftTreeSitter", package: "swift-tree-sitter"),
                .product(name: "TreeSitterSwift", package: "tree-sitter-swift"),
                .product(name: "TreeSitterPython", package: "tree-sitter-python"),
                .product(name: "TreeSitterGo", package: "tree-sitter-go"),
                .product(name: "TreeSitterRust", package: "tree-sitter-rust"),
                .product(name: "TreeSitterJavaScript", package: "tree-sitter-javascript"),
                .product(name: "TreeSitterTypeScript", package: "tree-sitter-typescript"),
                .product(name: "TreeSitterC", package: "tree-sitter-c"),
                .product(name: "TreeSitterCPP", package: "tree-sitter-cpp"),
                .product(name: "TreeSitterBash", package: "tree-sitter-bash"),
                .product(name: "TreeSitterRuby", package: "tree-sitter-ruby"),
                .product(name: "TreeSitterJSON", package: "tree-sitter-json"),
            ] + (managedEngines ? ["ShepherdKestrelBridge"] : [kestrelRPC]),
            swiftSettings: [.swiftLanguageMode(.v5)] + engineSettings
        ),
        // Kestrel's RPC server on its own, for the integration tests: the app serves it from its own executable
        // (`Shepherd --kestrel-rpc`), which a test process has none of.
        .executableTarget(
            name: "shepherd-kestrel-engine",
            dependencies: ["ShepherdSessions", .product(name: "KestrelRPC", package: "kestrel")],
            path: "Tests/ShepherdKestrelEngine"
        ),
        // The Codex adapter on its own, for the same reason.
        .executableTarget(name: "shepherd-codex-adapter", dependencies: ["ShepherdSessions"], path: "Tests/ShepherdCodexAdapter"),
        .executableTarget(
            name: "shepherd-cli",
            dependencies: ["ShepherdCore", "ShepherdProtocol"],
            swiftSettings: [.swiftLanguageMode(.v5)],
            // Embedded at Contents/MacOS; Xcode links ShepherdCore/ShepherdProtocol as frameworks
            // in Contents/Frameworks, which only this rpath reaches in a release build.
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
        // Tests come in two tiers (see docs/testing.md):
        //   *UnitTests — pure logic: no processes, sockets, windows, or sleeps. `swift test --filter UnitTests`.
        //   *IntegrationTests and ShepherdPreviewTests — real servers, stub pi, git, AppKit
        //   windows, rendered previews. `swift test --filter "IntegrationTests|PreviewTests"`.
        .testTarget(name: "ShepherdCoreUnitTests", dependencies: ["ShepherdCore"]),
        .testTarget(name: "ShepherdProtocolUnitTests", dependencies: ["ShepherdProtocol", "ShepherdTestKit"]),
        .testTarget(name: "ShepherdUIUnitTests", dependencies: [.product(name: "ShepherdUI", package: "ShepherdUI")]),
        .testTarget(name: "ShepherdRemoteUnitTests", dependencies: ["ShepherdCore", "ShepherdProtocol", "ShepherdRemote", "ShepherdTestKit"]),
        .testTarget(name: "ShepherdSidebarUnitTests", dependencies: ["ShepherdSidebar", "ShepherdCore", "ShepherdProtocol", "ShepherdRemote", "ShepherdTestKit",
                                                         .product(name: "ShepherdUI", package: "ShepherdUI")]),
        .testTarget(name: "ShepherdSessionsUnitTests", dependencies: ["ShepherdSessions", "ShepherdTestKit"], swiftSettings: engineSettings),
        .testTarget(name: "ShepherdAppUnitTests", dependencies: ["ShepherdApp", "ShepherdSidebar", "ShepherdViews", "ShepherdTestKit", "ShepherdTestSupport"], swiftSettings: engineSettings),
        .testTarget(name: "ShepherdSpeechUnitTests", dependencies: ["ShepherdSpeech", "ShepherdTestKit"]),
        .testTarget(name: "ShepherdCLIUnitTests", dependencies: ["shepherd-cli"]),
        .testTarget(name: "TerminalSurfaceKitUnitTests", dependencies: ["TerminalSurfaceKit", "ShepherdTestKit"],
                    resources: [.copy("Fixtures")]),
        .testTarget(name: "DesignSurfaceKitUnitTests", dependencies: ["DesignSurfaceKit", "ShepherdTestKit"]),
        // Test helpers every tier can use, with no Shepherd dependencies. Loading them isolates
        // the whole test process (scratch support and pi agent directories, PATH, ZDOTDIR) before
        // any test runs.
        .target(name: "ShepherdTestIsolation", path: "Tests/ShepherdTestIsolation"),
        .target(name: "ShepherdTestKit", dependencies: ["ShepherdTestIsolation"], path: "Tests/ShepherdTestKit"),
        .target(
            name: "ShepherdTestSupport",
            dependencies: ["ShepherdCore", "ShepherdProtocol", "ShepherdRemote", "ShepherdSessions", "ShepherdTestKit",
                           .product(name: "ShepherdUI", package: "ShepherdUI")],
            path: "Tests/ShepherdTestSupport",
            resources: [.copy("Resources/stub-pi.py"), .copy("Resources/stub-codex.py"), .copy("Resources/stub-agy.py"),
                        .copy("Resources/fake-pi-sdk.mjs")],
            // SwiftPM's per-target test bundles load from <products>/<test>.xctest/Contents/MacOS,
            // but binary dependencies such as Sparkle.framework live in <products>.
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@loader_path/../../.."],
                                          .when(platforms: [.macOS]))]
        ),
        .testTarget(name: "ShepherdSessionsIntegrationTests",
                    dependencies: ["ShepherdSessions", "ShepherdSidebar", "ShepherdTestSupport", "shepherd-kestrel-engine",
                                   "shepherd-codex-adapter"]
                        + (managedEngines ? ["ShepherdKestrelBridge", "ShepherdKestrelRuntime"] : []),
                    swiftSettings: engineSettings),
        .testTarget(
            name: "DesignSurfaceKitIntegrationTests",
            dependencies: ["DesignSurfaceKit", "ShepherdCore", "ShepherdProtocol", "ShepherdTestSupport"],
            exclude: ["Fixtures"]
        ),
        .testTarget(
            name: "ShepherdAppIntegrationTests",
            dependencies: ["ShepherdApp", "ShepherdSidebar", "ShepherdViews", "TerminalSurfaceKit", "DesignSurfaceKit", "ShepherdTestSupport", .product(name: "ShepherdUI", package: "ShepherdUI")],
            swiftSettings: engineSettings
        ),
        .testTarget(
            name: "ShepherdPreviewTests",
            dependencies: ["ShepherdApp", "ShepherdSidebar", "ShepherdViews", "ShepherdTestSupport", .product(name: "ShepherdUI", package: "ShepherdUI")]
        ),
    ]
)

if managedEngines {
    package.products.append(.executable(name: "ShepherdKestrelRuntime", targets: ["ShepherdKestrelRuntime"]))
    package.targets.append(.target(name: "ShepherdKestrelBridge", dependencies: ["ShepherdSessions"]))
    package.targets.append(.executableTarget(name: "ShepherdKestrelRuntime",
        dependencies: ["ShepherdKestrelBridge", "ShepherdSessions", kestrelRPC]))
}
