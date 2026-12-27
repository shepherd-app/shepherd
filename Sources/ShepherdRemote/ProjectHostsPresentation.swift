import Foundation
import ShepherdCore

/// Which other Macs can run a Project's threads, in words for its Spaces settings on the Mac and on iPhone and iPad. A Mac qualifies
/// when the Project's host setting permits it and it has a linked Space, or a checkout of a linked Space's repository
/// (`ProjectSpaceMatch`), which the owner links on the first assignment there.
public enum ProjectHostsPresentation {
    /// The other hosts that can run `link`'s Space, by name. `space` is that Space as its own host lists it.
    public static func runners(of link: ProjectSpaceLink, space: Space?, options: [ProjectHostOption]?, settings: LogicalProjectSettings) -> [String] {
        guard let space, let options else { return [] }
        return ProjectSpaceMatch.runners(of: space, options: options, settings: settings)
            .filter { $0.reference != link.destination }.map(\.name)
    }

    /// "Added by you", or "Added by the project · Oct 9": the link's own provenance and day.
    public static func provenance(_ link: ProjectSpaceLink) -> String {
        switch link.provenance {
        case .user: "Added by you"
        case .project: "Added by the project · " + Date(timeIntervalSince1970: link.linkedAt / 1000).formatted(.dateTime.month(.abbreviated).day())
        }
    }

    /// The Hosts row's note. `linked` pairs each link with its Space as its own host lists it (nil when unknown).
    public static func note(linked: [(link: ProjectSpaceLink, space: Space?)], options: [ProjectHostOption]?, settings: LogicalProjectSettings,
                            ownerName: String) -> String {
        let lead = "Where threads may run."
        guard let options, settings.hostPolicy == .anyConnected || settings.allowedHosts.contains(where: { $0 != .local }) else { return lead }
        let permitted = options.filter { $0.reference != .local && (settings.hostPolicy == .anyConnected || settings.allowedHosts.contains($0.reference)) }
        let names = permitted.filter { option in
            linked.contains { pair in
                pair.link.destination == option.reference || pair.space.map { space in (option.spaces ?? []).contains { ProjectSpaceMatch.matches($0, space) } } == true
            }
        }.map(\.name)
        // A Settings description is one line on the Mac: the news goes first and stays short.
        guard !names.isEmpty else { return "Only \(ownerName) has these spaces right now." }
        return "\(nativeJoinedList(names)) can run these spaces too."
    }
}
