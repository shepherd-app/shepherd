import SwiftUI

/// The links a press may hand to the system: web and mail, as the Mac terminal opens. Any other scheme (`vscode:`, `ssh:`,
/// `shortcuts:`) can drive an app from words that hide where they go.
public enum SHLinkSchemes {
    static func opens(_ url: URL) -> Bool {
        ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "")
    }

    /// `text` with every other link as plain words, for a `Text` that no prose router stands behind.
    public static func filtered(_ text: AttributedString) -> AttributedString {
        dropping(text) { !opens($0) }
    }

    /// `text` with the links `drops` picks as plain words.
    static func dropping(_ text: AttributedString, where drops: (URL) -> Bool) -> AttributedString {
        var text = text
        for run in text.runs where run.link.map(drops) ?? false {
            text[run.range].link = nil
            text[run.range].foregroundColor = nil
        }
        return text
    }
}

/// Where a link in prose goes. One router per prose view makes its `OpenURLAction` once, so the
/// environment below it is the same on every pull: a body that wrote a fresh action told every
/// link, image chip and task chip under it that its environment had changed. A plain class,
/// because nothing observes it; the view assigns `root` and `outer` in its body, which
/// invalidates nothing.
@MainActor final class SHProseLinkRouter {
    /// The folder a relative file link resolves against (`shProseFileRoot`).
    var root: URL?
    /// The conversation's own opener, which the link reaches once resolved.
    var outer: OpenURLAction?
    /// The threads a thread link opens (`shThreadLinks`).
    var threads: SHThreadLinks?
    /// The app's file actions (`shProseFileLinks`), where it has them.
    var files: SHProseFileLinks?
    /// Set only in a Project's conversation (`shProseTaskLinks`), whose opener takes its task links.
    var tasks: SHProseTaskLinks?
    /// What `Text` links call; made once, weakly bound.
    private(set) var action = OpenURLAction { _ in .discarded }

    init() {
        action = OpenURLAction { [weak self] url in self?.follow(url) ?? .discarded }
    }

    /// A `Text` link. A file link with no press target of its own (in thinking, or beside a chip) goes to the app's file
    /// actions too, never to the system, which would run a script.
    private func follow(_ url: URL) -> OpenURLAction.Result {
        if let files, SHProseFileLinks.isLocal(url), let file = SHProseLink.destination(url, root: root) {
            files.open(file, nil)
            return .handled
        }
        return open(url)
    }

    @discardableResult
    func open(_ url: URL) -> OpenURLAction.Result {
        // A thread link opens its thread here or nowhere: the internal scheme never reaches the conversation's opener or the system.
        if url.scheme?.lowercased() == SHThreadLinks.scheme {
            guard let threads, let link = threads.link(url) else { return .discarded }
            threads.open(link.id)
            return .handled
        }
        let task = tasks != nil && url.scheme == SHProseTaskLinks.scheme
        guard task || SHProseFileLinks.isLocal(url) || SHLinkSchemes.opens(url),
              let destination = SHProseLink.destination(url, root: root), let outer else { return .discarded }
        outer(destination)
        return .handled
    }
}

extension EnvironmentValues {
    /// The router of the prose view this is in: a class, compared by identity.
    @Entry var shProseLinkRouter: SHProseLinkRouter? = nil
}

private struct SHProseLinks: ViewModifier {
    @State private var router = SHProseLinkRouter()
    @Environment(\.shProseFileRoot) private var root
    @Environment(\.openURL) private var openURL
    @Environment(\.shThreadLinks) private var threads
    @Environment(\.shProseFileLinks) private var files
    @Environment(\.shProseTaskLinks) private var tasks

    func body(content: Content) -> some View {
        let _ = router.route(root: root, to: openURL, threads: threads, files: files, tasks: tasks)
        content
            .environment(\.openURL, router.action)
            .environment(\.shProseLinkRouter, router)
    }
}

private extension SHProseLinkRouter {
    func route(root: URL?, to outer: OpenURLAction, threads: SHThreadLinks?, files: SHProseFileLinks?,
               tasks: SHProseTaskLinks?) {
        self.root = root
        self.outer = outer
        self.threads = threads
        self.files = files
        self.tasks = tasks
    }
}

extension View {
    /// Resolves the links in this prose against `shProseFileRoot` and hands them to the opener the
    /// view inherits: `Text` links through `\.openURL` (file links to the app's file actions, where it has them), image and
    /// task-chip buttons through the router.
    func shProseLinks() -> some View { modifier(SHProseLinks()) }
}
