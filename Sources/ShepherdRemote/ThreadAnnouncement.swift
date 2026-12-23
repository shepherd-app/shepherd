/// What VoiceOver is told about the thread on screen, in the banners' words: the banner for it is
/// not posted while the thread is watched.
public enum ThreadAnnouncement: Equatable, Sendable {
    case question(String)
    case turnFinished
    case turnFailed

    public var text: String {
        switch self {
        case .question(let question): question.isEmpty ? "Question" : "Question: \(question)"
        case .turnFinished: "Turn finished"
        case .turnFailed: "Turn failed"
        }
    }
}

/// A thread store's newest announcement; the number tells two alike apart.
public struct ThreadAnnouncementEvent: Equatable, Sendable {
    public let number: Int
    public let announcement: ThreadAnnouncement
}
