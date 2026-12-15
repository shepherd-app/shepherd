import SwiftUI

extension KeyPress {
    /// This press as the shared list-key classifier reads it (`ListNavigation` in
    /// ShepherdRemote, the same one the Mac's key-down monitor answers): a physical key code
    /// for the special keys, the typed character for the rest.
    var listKey: (code: UInt16, chars: String)? {
        switch key {
        case .downArrow: return (125, "")
        case .upArrow: return (126, "")
        case .return: return (36, "")
        case .escape: return (53, "")
        case .delete: return (51, "")
        case .tab: return (48, "\t")
        default: return (0, String(key.character))
        }
    }
}
