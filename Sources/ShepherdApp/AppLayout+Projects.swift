import SwiftUI
import ShepherdUI

extension AppLayout {
    /// SettingsProjects: rows at least 64pt.
    static let projectsRowHeight: CGFloat = 64
    static let projectsHostSize: CGFloat = 12.5
    static let projectsPathSize: CGFloat = 11.5
    /// ProjectSettings' form: the retry stepper's ceiling; ProjectAdd's dialog width.
    static let spaceFormStepperMax = 99
    static let spaceAddWidth: CGFloat = 560
    /// ProjectResourceManager's editor dialog.
    static let resourceDescriptionHeight: CGFloat = 56
    static let resourceBodyHeight: CGFloat = 150
    static let resourceAgentBodyHeight: CGFloat = 84
    static let projectSideLineExtra: CGFloat = 3
    static let projectFileSize: CGFloat = 12
    static let projectEditorLineHeight: CGFloat = 20
    static let projectEditorGutter: CGFloat = 36
    static let projectEditorInset: CGFloat = 10
    static let projectSideGap: CGFloat = 14
    static let projectDotSize: CGFloat = 6
    static let projectReadRowHeight: CGFloat = 46
    static let projectReadingTracking: CGFloat = 0.06
}
