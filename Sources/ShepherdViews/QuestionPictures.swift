import ShepherdProtocol
import ShepherdRemote
import ShepherdUI
import SwiftUI

/// Each option's picture as a question draws it, by number.
@MainActor public func drawnQuestionPictures(_ prompt: NativeQuestionPrompt, _ pictures: NativeQuestionPictures) -> [Int: SHQuestionPicture] {
    var drawn: [Int: SHQuestionPicture] = [:]
    for option in prompt.options {
        switch pictures.picture(option) {
        case .loading?: drawn[option.number] = .loading
        case .drawn(let image)?:
            drawn[option.number] = .picture(Image(decorative: image, scale: 2), size: CGSize(width: image.width, height: image.height))
        case nil: break
        }
    }
    return drawn
}
