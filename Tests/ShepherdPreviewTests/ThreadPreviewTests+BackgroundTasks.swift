import Foundation
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI
import ShepherdViews
import SwiftUI
import Testing
@testable import ShepherdApp

/// BackgroundTasks: the commands an agent left running, above the composer, from a snapshot a host served.
extension ThreadPreviewTests {
    private static func backgroundSnapshot() -> NativeThreadSnapshot {
        let now = Date.now.timeIntervalSince1970 * 1000
        func launch(_ id: String, _ name: String, _ command: String, ago: Double) -> NativeThreadMessage {
            var call = ActivityThreads.tool(id, "bash", ["command": command, "description": name], start: now - ago, end: now - ago + 2_100)
            call.blocks = [NativeThreadBlock(kind: .text, text: "Command running in background with ID: \(id). Output is being written to: /tmp/tasks/\(id).output. You will be notified when it completes.")]
            return call
        }
        var snapshot = ActivityThreads.snapshot([
            ActivityThreads.user("u1", "Move refunds to the new picker and check it on iOS and the web.", at: now - 400_000),
            ActivityThreads.assistant("a1", "The picker is in on both platforms. Building and testing it now.", at: now - 312_000),
            launch("b1", "Build the iOS app", "xcodebuild -scheme Checkout -sdk iphonesimulator build", ago: 309_000),
            ActivityThreads.assistant("a2", "The build is going. The tests and the linter can run beside it.", at: now - 125_000),
            launch("b3", "Lint the workspace", "npm run lint", ago: 124_000),
            launch("b2", "Run the integration tests", "npm run test:integration", ago: 102_000),
            ActivityThreads.assistant("a3", "I'll go through the results when they finish.", at: now - 98_000, status: "stop"),
        ], running: true)
        snapshot.supportedActions.append("backgroundTasks")
        snapshot.backgroundWork = "Build the iOS app, Run the integration tests"
        snapshot.backgroundSince = now - 98_000
        snapshot.backgroundTasks = [
            NativeBackgroundTask(id: "b1", title: "Build the iOS app", detail: "xcodebuild -scheme Checkout -sdk iphonesimulator build",
                                 startedAt: now - 309_000, hasOutput: true),
            NativeBackgroundTask(id: "b2", title: "Run the integration tests", detail: "npm run test:integration", startedAt: now - 102_000, hasOutput: true),
            NativeBackgroundTask(id: "b3", title: "Lint the workspace", detail: "npm run lint", state: .failed, startedAt: now - 124_000,
                                 endedAt: now - 100_000, hasOutput: true),
        ]
        return snapshot
    }

    func backgroundTasks() async throws {
        let fixture = ThreadFixture(try Self.served(Self.backgroundSnapshot(), live: []))
        defer { fixture.store.stop() }
        try await Preview.render("background-tasks", size: Self.visibilitySize,
                                 ready: { fixture.store.ready && fixture.store.backgroundTasks.count == 3 }) {
            fixture.thread(title: "Move refunds to the new picker")
        }
    }

    /// A row open on its output, at each size.
    func backgroundTaskOutput() async throws {
        let fixture = ThreadFixture(try Self.served(Self.backgroundSnapshot(), live: []))
        defer { fixture.store.stop() }
        let lines = ["CompileSwift normal arm64 RefundPicker.swift", "CompileSwift normal arm64 RefundScreen.swift", "Ld Checkout.app/Checkout normal"]
        try await Preview.render("background-task-output", size: CGSize(width: 800, height: 720),
                                 ready: { fixture.store.ready && fixture.store.backgroundTasks.count == 3 }) {
            VStack(spacing: SH.Space.xxl) {
                BackgroundTaskTray(store: fixture.store, size: .pointer, enabled: false, open: "b1", output: .lines(lines)).frame(width: 720)
                BackgroundTaskTray(store: fixture.store, size: .phone, enabled: false, open: "b3", output: .lines([])).frame(width: 358)
            }
            .padding(SH.Space.xxl)
            .background(Color.sh.bgWindow)
            .task { await fixture.store.run(request: fixture.request) }
        }
    }
}
