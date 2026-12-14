import Foundation
import ShepherdSessions

/// Settings ▸ Pi's view of Shepherd's own pi: its sign-ins, custom providers and the extensions
/// kept in its home (brought over long ago, Shepherd's own now). Shepherd is isolated from
/// standalone pi: nothing is read from or copied from the user's own pi, and there is no
/// re-import. Every read and write runs off the main thread against Shepherd's pi home
/// (`YourPiImport`); what views draw is the latest `survey`, a plain value.
@MainActor @Observable
final class YourPiModel {
    /// Shepherd's pi as last read; nil until the first read.
    private(set) var survey: YourPiSurvey?
    /// A failed switch or add, by row, shown inline.
    private(set) var problems: [String: String] = [:]
    /// Rows with a switch or add under way.
    private(set) var busy: Set<String> = []

    @ObservationIgnored let pi: PiSetup
    /// A fixed survey (previews) is never read again.
    @ObservationIgnored private let fixed: Bool

    init(pi: PiSetup, survey: YourPiSurvey? = nil) {
        self.pi = pi
        self.survey = survey
        fixed = survey != nil
    }

    /// Re-reads Shepherd's pi home.
    func refresh() async {
        guard !fixed else { return }
        let pi = pi
        let next = await Task.detached(priority: .userInitiated) { pi.importedState().survey() }.value
        if next != survey { survey = next }
    }

    /// The row an extension switch belongs to.
    static func extensionRowID(_ destination: String) -> String { "extension:\(destination)" }

    /// Switches one of Shepherd's extensions on or off (on also tries a failed one again): new
    /// agents load it, running ones on `/reload`.
    func setExtension(_ destination: String, on: Bool) async {
        await run(Self.extensionRowID(destination)) { pi in try pi.importedState().setExtension(destination, on: on) }
        onExtensionsChanged?()
    }

    /// The row an add's problem shows on (Settings ▸ Tools ▸ Extensions).
    static let addExtensionRow = "extensions:add"

    /// Adds an extension from a file or folder on this Mac, or a Git repository URL, switched on.
    func addExtension(_ source: ExtensionSource) async {
        await run(Self.addExtensionRow) { pi in
            switch source {
            case .path(let url): try pi.importedState().addExtension(from: url)
            case .git(let url): try pi.importedState().addExtension(git: url)
            }
        }
        onExtensionsChanged?()
    }

    enum ExtensionSource: Sendable { case path(URL), git(String) }

    /// Removes an extension's copy: new agents start without it.
    func removeExtension(_ destination: String) async {
        await run(Self.extensionRowID(destination)) { pi in try pi.importedState().removeExtension(destination) }
        onExtensionsChanged?()
    }

    /// Extensions changed: Sign-in lists the providers they register afresh.
    @ObservationIgnored var onExtensionsChanged: (() -> Void)?

    private func run(_ row: String, _ body: @escaping @Sendable (PiSetup) throws -> Void) async {
        guard !fixed, !busy.contains(row) else { return }
        busy.insert(row)
        let pi = pi
        let failure: String? = await Task.detached(priority: .userInitiated) {
            if let problem = pi.prepare() { return problem.message }
            do { try body(pi) } catch { return String(describing: error) }
            return nil
        }.value
        busy.remove(row)
        if problems[row] != failure { problems[row] = failure }
        await refresh()
    }
}
