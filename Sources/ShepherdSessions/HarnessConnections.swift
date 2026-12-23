import Foundation

/// The person's proxies and SSH agent, which Codex and Antigravity threads get as pi's do. A proxy's address can hold a
/// password: it goes in an environment only, never in argv or a log.
enum HarnessConnections {
    static let sshAgent = "SSH_AUTH_SOCK"
    static let proxies = ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY"].flatMap { [$0, $0.lowercased()] }

    /// What a launch may be given. Only full access reaches the person's SSH agent.
    static func names(fullAccess: Bool) -> [String] { fullAccess ? proxies + [sshAgent] : proxies }

    /// As the login shell sets them; nil when it can't be read. Blocking the first time.
    static func read() -> [String: String]? {
        LoginShell.exported.map { shell in shell.filter { names(fullAccess: true).contains($0.key) } }
    }

    /// `host` with `shell`'s connections in place of its own, as pi's launch through the login shell has them.
    static func apply(_ shell: [String: String]?, to host: [String: String]) -> [String: String] {
        guard let shell else { return host }
        return host.filter { !names(fullAccess: true).contains($0.key) }.merging(shell) { $1 }
    }
}
