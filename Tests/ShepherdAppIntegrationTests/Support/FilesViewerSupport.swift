import AppKit
import Foundation
import ShepherdTestSupport
@testable import ShepherdApp

/// The files viewer's code editor under `view`.
@MainActor
func editor(in view: NSView) -> NSTextView? {
    if let text = view as? NSTextView, text.usesFindBar, text.isSelectable { return text }
    for child in view.subviews {
        if let found = editor(in: child) { return found }
    }
    return nil
}

/// A scratch folder holding `files`, its tree loaded and `selected` open. The caller removes `root`.
@MainActor
func scratchFileTree(_ files: [String: String], selecting selected: String? = nil) async throws -> (root: URL, model: FileTreeModel) {
    let root = try makeScratchDirectory()
    for (name, contents) in files {
        try contents.write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }
    let model = FileTreeModel(rootPath: root.path)
    await model.loadRoot()
    if let selected { await model.select(path: root.appendingPathComponent(selected).path) }
    return (root, model)
}
