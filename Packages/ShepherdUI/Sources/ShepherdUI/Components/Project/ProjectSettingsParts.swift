import SwiftUI

/// The measures of the Project popup (the New project sheet's model and space choices) that no token already holds, taken from
/// the ProjectLead boards. Project settings themselves are drawn as Settings pages and use none of these.
public enum SHProjectSettingsMetrics {
    /// A board's 1pt line.
    public static let line: CGFloat = 1
    /// A pressed button sinks half a point, as the shared button does (`SHButtonStyle`).
    public static let pressOffset: CGFloat = 0.5
}
