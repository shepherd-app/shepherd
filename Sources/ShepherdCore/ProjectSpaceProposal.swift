import Foundation

/// References are relative to the Project owner. A binding changes when that owner's saved
/// destination changes; a viewer's similarly named host is never interchangeable.
public enum ProjectHostReference: Codable, Hashable, Sendable {
    case local
    case remote(hostID: UUID, bindingID: UUID)
}

public struct ProjectHostOption: Codable, Hashable, Sendable {
    public var reference: ProjectHostReference
    public var name: String
    /// Visible executor Spaces from the owner's authenticated connection, never path mappings.
    public var spaces: [Space]?
    public init(reference: ProjectHostReference, name: String, spaces: [Space]? = nil) {
        self.reference = reference; self.name = name; self.spaces = spaces
    }
}

public enum ProjectHostPolicy: String, Codable, Sendable { case selected, anyConnected }

public struct ProjectSpaceProposal: Codable, Hashable, Sendable, Identifiable {
    public enum Phase: String, Codable, Sendable { case pending, accepted, denied }
    public var id: UUID
    public var operationID: UUID
    public var path: String?
    public var spaceID: SpaceID?
    public var displayPath: String
    public var phase: Phase
    public var originTaskID: ProjectTaskID?
    public var revision: UInt64
    public init(id: UUID, operationID: UUID, path: String? = nil, spaceID: SpaceID? = nil,
                displayPath: String, phase: Phase = .pending, originTaskID: ProjectTaskID? = nil, revision: UInt64 = 1) {
        self.id = id; self.operationID = operationID; self.path = path; self.spaceID = spaceID
        self.displayPath = displayPath; self.phase = phase; self.originTaskID = originTaskID; self.revision = revision
    }
}

/// Another Mac runs a Project's linked Space when it has a checkout of the same repository (the same `repoKey`). The owner links
/// that Mac's Space on the first assignment there, so the person never links each Mac by hand.
public enum ProjectSpaceMatch {
    public static func matches(_ candidate: Space, _ linked: Space) -> Bool {
        guard !candidate.hidden, let repo = candidate.repoKey, !repo.isEmpty else { return false }
        return repo == linked.repoKey
    }

    /// The other hosts `settings` permit that can run `linked`, in the owner's order.
    public static func runners(of linked: Space, options: [ProjectHostOption], settings: LogicalProjectSettings) -> [ProjectHostOption] {
        options.filter { option in
            option.reference != .local && (settings.hostPolicy == .anyConnected || settings.allowedHosts.contains(option.reference))
                && (option.spaces ?? []).contains { matches($0, linked) }
        }
    }
}
