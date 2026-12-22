// swift-tools-version: 6.0
import PackageDescription

// The one Sentry build the Mac app links. sentry-cocoa's own manifest makes every checkout and derived data folder
// unpack all seven variants (3.1 GB). To update, copy the url and checksum from its Package.swift at the new tag.
let package = Package(
    name: "SentryStatic",
    products: [.library(name: "Sentry", targets: ["Sentry", "SentryCppHelper"])],
    targets: [
        .binaryTarget(
            name: "Sentry",
            url: "https://github.com/getsentry/sentry-cocoa/releases/download/9.30.1/Sentry.xcframework.zip",
            checksum: "bf6bc2308b9f1d11cc0d5ad5a324dbe300afa37c8391809ecb6dd3758fa728e2"
        ),
        // The static library needs libc++, and a binary target can't carry linker settings.
        .target(name: "SentryCppHelper", linkerSettings: [.linkedLibrary("c++")]),
    ]
)
