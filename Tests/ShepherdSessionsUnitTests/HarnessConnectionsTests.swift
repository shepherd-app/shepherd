import Testing
@testable import ShepherdSessions

@Suite("Harness connections")
struct HarnessConnectionsTests {
    @Test func theLoginShellsProxiesAndAgentReplaceTheHosts() {
        let host = ["PATH": "/usr/bin", "SSH_AUTH_SOCK": "/host/agent", "HTTP_PROXY": "http://host.fixture"]
        let shell = LoginShell.$suppliedEnvironment.withValue(["PATH": "/login/bin", "SSH_AUTH_SOCK": "/login/agent",
                                                              "https_proxy": "http://login.fixture", "OTHER": "1"]) { HarnessConnections.read() }
        #expect(HarnessConnections.apply(shell, to: host)
                == ["PATH": "/usr/bin", "SSH_AUTH_SOCK": "/login/agent", "https_proxy": "http://login.fixture"])
        #expect(HarnessConnections.apply([:], to: host) == ["PATH": "/usr/bin"])
        #expect(HarnessConnections.apply(nil, to: host) == host, "a shell that can't be read leaves the host's own")
    }
}
