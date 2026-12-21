import Foundation

/// Reproduce the notice files in the reviewed sdkSha256, including the companion
/// driver attribution. The driver itself isn't part of this download.
struct PiUpstreamNotices {
    private var texts = [String: (String, String)]()

    mutating func add(location: String, manifest: [String: Any], members: [String: Data]) throws {
        let names = members.keys.filter { $0.uppercased().hasPrefix("LICENSE") || $0.uppercased().hasPrefix("LICENCE") }
        if let name = names.min(), let data = members[name], let text = String(data: data, encoding: .utf8) {
            texts[location] = (name, text)
        } else if location.hasPrefix("@aws-sdk/"), manifest["license"] as? String == "Apache-2.0",
                  let (_, text) = texts["@aws-sdk/core"] {
            texts[location] = ("Apache-2.0, from @aws-sdk/core/LICENSE", text)
        } else {
            texts[location] = ("MIT, from package.json", String(decoding: try Self.mitLicense(manifest), as: UTF8.self))
        }
    }

    func render(for inputs: PiUpstreamInputs) -> Data {
        var lines = [
            "Third-party notices for pi \(inputs.version) as shipped in Shepherd",
            "",
            "pi's bundle (Resources/pi-engine/dist/bundle) compiles in the packages below, resolved by",
            "pi's npm-shrinkwrap.json or pi.dev's release lockfile. esbuild and its platform packages are not shipped.",
            "",
        ]
        for (location, archive) in inputs.modules.sorted(by: { $0.key < $1.key }) {
            let license = inputs.licenses["node_modules/" + location] ?? "UNKNOWN"
            lines.append("  \(archive.name) \(archive.version)  \(license)")
        }
        lines.append("")
        let rule = String(repeating: "=", count: 72)
        for (location, entry) in texts.sorted(by: { $0.key < $1.key }) {
            var text = entry.1
            while text.last?.isWhitespace == true { text.removeLast() }
            lines += [rule, "\(location) (\(entry.0))", rule, "", text, ""]
        }
        let driver = "Helpers/ShepherdComputerUse.app: Cua Driver \(inputs.computerUseVersion) (https://github.com/trycua/cua)"
        lines += [rule, driver, rule, "", Self.mit(holder: "2025 Cua AI, Inc."), ""]
        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }

    static func mitLicense(_ manifest: [String: Any]) throws -> Data {
        let author = manifest["author"] as? String ?? (manifest["author"] as? [String: Any])?["name"] as? String
        guard manifest["license"] as? String == "MIT",
              let holder = author?.trimmingCharacters(in: .whitespacesAndNewlines), !holder.isEmpty
        else { throw HarnessFailure.layout }
        return Data((mit(holder: holder) + "\n").utf8)
    }

    private static func mit(holder: String) -> String {
        """
        MIT License

        Copyright (c) \(holder)

        Permission is hereby granted, free of charge, to any person obtaining a copy
        of this software and associated documentation files (the "Software"), to deal
        in the Software without restriction, including without limitation the rights
        to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
        copies of the Software, and to permit persons to whom the Software is
        furnished to do so, subject to the following conditions:

        The above copyright notice and this permission notice shall be included in all
        copies or substantial portions of the Software.

        THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
        IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
        FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
        AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
        LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
        OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
        SOFTWARE.
        """
    }
}
