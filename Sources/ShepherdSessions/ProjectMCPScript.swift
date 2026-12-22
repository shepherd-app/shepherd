import Foundation

/// The canonical bridge lives in Extensions/shepherd-project-mcp-sign-in.mjs.
enum ProjectMCPScript {
    static func install(in directory: URL) throws -> URL {
        try PiSignInScript.install(in: directory, name: "shepherd-project-mcp-sign-in.mjs")
    }
    static var source: String { EmbeddedExtensions.source("shepherd-project-mcp-sign-in.mjs") }
}
