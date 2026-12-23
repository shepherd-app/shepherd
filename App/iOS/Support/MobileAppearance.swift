import SwiftUI

/// Settings ▸ Appearance: follow the system, or keep Shepherd light or dark, and what a thread shows. Local to this
/// device, never sent to a host.
@MainActor
@Observable
final class MobileAppearance {
    enum Mode: String, CaseIterable, Identifiable, Sendable {
        case system, light, dark

        var id: String { rawValue }

        var title: String {
            switch self {
            case .system: "System"
            case .light: "Light"
            case .dark: "Dark"
            }
        }

        var colorScheme: ColorScheme? {
            switch self {
            case .system: nil
            case .light: .light
            case .dark: .dark
            }
        }
    }

    static let defaultsKey = "shepherd.ios.appearance"

    var mode: Mode {
        didSet { if mode != oldValue { defaults.set(mode.rawValue, forKey: Self.defaultsKey) } }
    }

    static let editedFilesKey = "shepherd.ios.thread.showsEditedFiles"

    /// A reply that edited files ends with the "Edited N files" card. Off hides only the card: Changes still opens.
    var showsEditedFiles: Bool {
        didSet { if showsEditedFiles != oldValue { defaults.set(showsEditedFiles, forKey: Self.editedFilesKey) } }
    }

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        mode = defaults.string(forKey: Self.defaultsKey).flatMap(Mode.init(rawValue:)) ?? .system
        showsEditedFiles = defaults.object(forKey: Self.editedFilesKey) as? Bool ?? true
    }
}
