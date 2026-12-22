// swift-tools-version: 6.0
import PackageDescription

// The two Sentry builds the apps link: static on the Mac, dynamic on iOS. sentry-cocoa's own manifest makes every
// checkout and derived data folder unpack all seven variants (3.1 GB). To update, copy each url and checksum from its
// Package.swift at the new tag. Both stay in one package so scripts/managed_dev.py finds them offline.
let release = "https://github.com/getsentry/sentry-cocoa/releases/download/9.30.1/"
let package = Package(
    name: "Sentry",
    products: [
        .library(name: "Sentry", targets: ["Sentry", "SentryCppHelper"]),
        .library(name: "Sentry-Dynamic", targets: ["Sentry-Dynamic"]),
    ],
    targets: [
        .binaryTarget(name: "Sentry", url: release + "Sentry.xcframework.zip",
                      checksum: "bf6bc2308b9f1d11cc0d5ad5a324dbe300afa37c8391809ecb6dd3758fa728e2"),
        .binaryTarget(name: "Sentry-Dynamic", url: release + "Sentry-Dynamic.xcframework.zip",
                      checksum: "59d6ad91d58638686446344c4b8392731f113ea5b09d48034beb3c1728130fb4"),
        // The static library needs libc++, and a binary target can't carry linker settings.
        .target(name: "SentryCppHelper", linkerSettings: [.linkedLibrary("c++")]),
    ]
)
