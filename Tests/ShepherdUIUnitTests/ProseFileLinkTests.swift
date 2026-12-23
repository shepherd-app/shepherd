import Foundation
import Testing
@testable import ShepherdUI

/// A Markdown link to a local file resolves in the agent's folder, and only where that folder is on this device.
@Suite("Prose file links")
@MainActor
struct ProseFileLinkTests {
    @Test(arguments: [
        ("temporal/PLAN.md", "/work" as String?, "/work/temporal/PLAN.md" as String?),
        ("./temporal/PLAN.md", "/work", "/work/temporal/PLAN.md"),
        ("../other/a.swift", "/work/repo", "/work/other/a.swift"),
        ("docs/my%20plan.md", "/work", "/work/docs/my plan.md"),
        ("/tmp/a.md", "/work", "/tmp/a.md"),
        ("file:///tmp/a.md", "/work", "/tmp/a.md"),
        ("~/notes.md", "/work", FileManager.default.homeDirectoryForCurrentUser.appending(path: "notes.md").path),
        // The line (and column) an agent writes after a path is not part of the file's name.
        ("Sources/App/ThreadView.swift:42", "/work", "/work/Sources/App/ThreadView.swift"),
        ("Sources/App/ThreadView.swift:42:7", "/work", "/work/Sources/App/ThreadView.swift"),
        ("/tmp/a.swift:42", "/work", "/tmp/a.swift"),
        ("~/notes.md:3", "/work", FileManager.default.homeDirectoryForCurrentUser.appending(path: "notes.md").path),
        ("file:///tmp/a.md:42", "/work", "/tmp/a.md"),
        ("ThreadView.swift:42", "/work", "/work/ThreadView.swift"),
        ("ThreadView.swift:42:7", "/work", "/work/ThreadView.swift"),
        ("ThreadView.swift:42", nil, nil),
        // A host and port is not a file.
        ("localhost:3000", "/work", nil),
        ("example.com:8080", "/work", nil),
        // Web and other schemes are not files.
        ("https://example.com/PLAN.md", "/work", nil),
        ("mailto:a@b.c", "/work", nil),
        // A remote agent's files are not here: never a same-named file on this device.
        ("temporal/PLAN.md", nil, nil),
        ("/tmp/a.md", nil, nil),
        ("file:///tmp/a.md", nil, nil),
        ("~/notes.md", nil, nil),
    ])
    func linksResolveOnlyWhereTheFilesAre(link: String, root: String?, path: String?) throws {
        let url = try #require(URL(string: link))
        let resolved = SHProseFileLinks.resolve(url, root: root.map { URL(fileURLWithPath: $0, isDirectory: true) })
        #expect(resolved?.path == path.map { URL(fileURLWithPath: $0).standardizedFileURL.path })
    }

    @Test(arguments: [
        ("Sources/A.swift:42", "file:///work/Sources/A.swift"),
        ("A.swift:42:7", "file:///work/A.swift"),
        ("file:///tmp/a.md:42", "file:///tmp/a.md"),
    ])
    func aLinkNamingALineStaysALinkAndOpensTheFile(link: String, destination: String) throws {
        let text = SHProseInline.styled("[here](\(link))")
        let url = try #require(text.runs.compactMap(\.link).first, "drawn as a link")
        #expect(SHProseLink.destination(url, root: URL(fileURLWithPath: "/work", isDirectory: true))?.absoluteString == destination)
    }

    @Test func aRemoteAgentsFileLinkIsOnlyWords() {
        let text = SHProseInline.styled("See [plan](temporal/PLAN.md) and [site](https://example.com).")
        let inert = SHProseFileLinks.inert(text)
        #expect(inert.runs.compactMap(\.link) == [URL(string: "https://example.com")!])
        #expect(SHProseFileLinks.hasLocalLink(text) && !SHProseFileLinks.hasLocalLink(inert))
        let actions = SHProseFileLinks(editorName: { _ in "" }, editors: { [] }, open: { _, _ in }, reveal: { _ in })
        #expect(SHProseFileLinks.targets(text, root: nil, actions: actions) == nil)
        #expect(SHProseFileLinks.targets(text, root: URL(fileURLWithPath: "/work"), actions: actions) == actions)
    }
}
