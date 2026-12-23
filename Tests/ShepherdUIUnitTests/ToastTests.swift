import Testing
@testable import ShepherdUI

@Suite("Toast")
struct ToastTests {
    @Test func anActionWaitsForAssistiveUseAndThePointer() {
        func stays(action: Bool, voiceOver: Bool = false, switchControl: Bool = false, pointer: Bool = false) -> Bool {
            let lifetime = SHToast.lifetime(hasAction: action, voiceOver: voiceOver, switchControl: switchControl, pointerOver: pointer)
            #expect(lifetime == nil || lifetime == .seconds(4))
            return lifetime == nil
        }
        #expect(!stays(action: false))
        #expect(!stays(action: false, voiceOver: true, switchControl: true, pointer: true))
        #expect(!stays(action: true))
        #expect(stays(action: true, voiceOver: true))
        #expect(stays(action: true, switchControl: true))
        #expect(stays(action: true, pointer: true))
    }

    @MainActor @Test func theAnnouncementNamesTheActionOnlyWhenThereIsOne() {
        #expect(SHToast(.idle, message: "Removed pdf", action: .init("Undo") {}).announcement == "Removed pdf, Undo")
        #expect(SHToast(.done, subject: "worker", message: "finished").announcement == "worker finished")
    }
}
