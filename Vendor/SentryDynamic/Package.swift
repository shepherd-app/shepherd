// swift-tools-version: 6.0
import PackageDescription

// The one Sentry build the iPhone and iPad app links. sentry-cocoa's own manifest makes every checkout and derived data folder
// unpack all seven variants (3.1 GB). To update, copy the url and checksum from its Package.swift at the new tag.
let package = Package(
    name: "SentryDynamic",
    products: [.library(name: "Sentry-Dynamic", targets: ["Sentry-Dynamic"])],
    targets: [
        .binaryTarget(
            name: "Sentry-Dynamic",
            url: "https://github.com/getsentry/sentry-cocoa/releases/download/9.30.1/Sentry-Dynamic.xcframework.zip",
            checksum: "59d6ad91d58638686446344c4b8392731f113ea5b09d48034beb3c1728130fb4"
        ),
    ]
)
