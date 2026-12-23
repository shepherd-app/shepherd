import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdSessions
@testable import ShepherdApp

/// Changing where an app is available keeps its Folder naming the same place (Settings › Apps).
@MainActor
struct AppEditorTests {
    static let space = Space(id: SpaceID(rawValue: "payments"), name: "payments", path: "/Users/sam/code/payments")

    static func model() -> AppsModel {
        let model = AppsModel(home: "/Users/sam")
        model.spaces = { [space] }
        return model
    }

    @Test(arguments: [
        ("web", "~/code/payments/web"),
        ("", "~/code/payments"),
    ])
    func aSpacesAppMovedToThisMacKeepsItsFolder(folder: String, moved: String) {
        let model = Self.model()
        model.edit(AppDefinition(name: "Web", command: "pnpm dev", folder: folder), scope: .space(Self.space.id))
        model.editor?.scope = .mac
        #expect(model.editor?.folder == moved)
    }

    @Test(arguments: [
        ("~/code/payments/web", "web"),
        ("/Users/sam/code/payments", ""),
        ("~/tools", ""),
        ("", ""),
    ])
    func thisMacsAppMovedToASpaceKeepsAFolderInsideIt(folder: String, moved: String) {
        let model = Self.model()
        model.edit(AppDefinition(name: "Web", command: "pnpm dev", folder: folder), scope: .mac)
        model.editor?.scope = .space(Self.space.id)
        #expect(model.editor?.folder == moved)
        #expect(model.editor?.folders.contains(moved) == true, "the menu has what is chosen")
    }

    @Test func anotherSpaceKeepsOnlyAFolderItAlsoHas() {
        func moved(_ folder: String) -> String {
            AppEditor.folder(folder, from: "/a", to: "/b", home: "/Users/sam", spaceFolders: ["", "web"], adding: false)
        }
        #expect(moved("web") == "web")
        #expect(moved("api") == "")
    }

    @Test func aNewAppWithNoFolderChosenKeepsNone() {
        let model = Self.model()
        model.add(scope: .space(Self.space.id))
        model.editor?.scope = .mac
        #expect(model.editor?.folder == "")
    }
}
