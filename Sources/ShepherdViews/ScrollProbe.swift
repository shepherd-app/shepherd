import ShepherdRemote
import SwiftUI

extension NativeScrollProbe {
    public init(_ geometry: ScrollGeometry) {
        self.init(content: geometry.contentSize.height, offset: geometry.contentOffset.y,
                  container: geometry.containerSize.height, insetTop: geometry.contentInsets.top,
                  insetBottom: geometry.contentInsets.bottom)
    }
}
