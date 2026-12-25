import Foundation
import ShepherdProtocol

/// Settings ▸ Pi ▸ Answer style: installed beside the service tier extension and loaded by an agent's own pi only
/// (`StatusExtension.command`). It rereads the home's file on every request; no file is pi's own default.
enum AnswerStyleExtension {
    static let fileName = "shepherd-answer-style.ts"
    static let environmentKey = "SHEPHERD_EXT_ANSWER_STYLE"

    static func path(in home: PiHome) -> String { home.directory.appendingPathComponent(fileName).path }
    static func file(in home: PiHome) -> URL { home.directory.appendingPathComponent("answer-style.json") }

    static func install(in home: PiHome) throws {
        try PiHome.write(Data(extensionSource.utf8), to: URL(fileURLWithPath: path(in: home)), mode: 0o600)
    }

    /// Writes the chosen style, or removes the file at Default.
    static func write(_ values: HarnessSettings.Values, in home: PiHome) throws {
        let style = HarnessSettings.value("pi", HarnessSettings.Option.answerStyle, in: values)
        let file = file(in: home)
        guard home.contains(file.path) else { throw PiHomeError("\(file.path) leads outside Shepherd's pi home") }
        if style == HarnessSetting.unset {
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
            return
        }
        try FileManager.default.createDirectory(at: home.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try PiHome.write(Data(#"{"verbosity":"\#(style)"}"#.utf8), to: file, mode: 0o600)
    }

    static var extensionSource: String { EmbeddedExtensions.source(fileName) }
}
