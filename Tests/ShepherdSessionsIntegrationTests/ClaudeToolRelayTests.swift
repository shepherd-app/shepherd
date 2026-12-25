import Darwin
import Foundation
import Testing
@testable import ShepherdSessions
import ShepherdTestSupport

/// Which processes may call Shepherd's tools through a Claude thread's relay.
@Suite(.integrationTimeLimit)
struct ClaudeToolRelayTests {
    /// The adapter keeps running through an update in place, after which macOS names its own file somewhere else
    /// while the tool proxy it admits is the new program at the old path.
    @Test(arguments: ["/Applications/.previous/Shepherd", nil] as [String?])
    func theRelayStillAdmitsOnlyItsProxyAfterAnUpdate(movedTo: String?) throws {
        let installed = "/Applications/Stub.app/Contents/MacOS/Shepherd"
        let adapter = getpid()
        let cli: pid_t = 100_001, proxy: pid_t = 100_002, shell: pid_t = 100_003, server: pid_t = 100_004
        let shellProxy: pid_t = 100_005, stranger: pid_t = 100_006, otherCLI: pid_t = 100_007
        let parents = [cli: adapter, proxy: cli, shell: cli, server: cli, shellProxy: shell, stranger: otherCLI, otherCLI: 1]
        let paths = Locked<[pid_t: String]>([adapter: installed, proxy: installed, shell: "/bin/zsh", server: "/usr/local/bin/mcp-server",
                                            shellProxy: installed, stranger: installed])
        let relay = ClaudeToolRelay(processes: .init(parent: { parents[$0] }, executable: { pid in paths.withValue { $0[pid] } })) { _ in }
        try relay.start()
        defer { relay.stop() }
        #expect(relay.admits(proxy))
        paths.withValue { $0[adapter] = movedTo }
        #expect(relay.admits(proxy), "the update moved the adapter's own file")
        #expect(!relay.admits(shell), "a shell the CLI started")
        #expect(!relay.admits(server), "another MCP server the CLI started")
        #expect(!relay.admits(shellProxy), "Shepherd run from a thread's shell")
        #expect(!relay.admits(stranger), "another process's child")
        // A program at the path the adapter's file moved to is not Shepherd's install path.
        if let movedTo {
            paths.withValue { $0[server] = movedTo }
            #expect(!relay.admits(server))
        }
    }
}
