import Foundation
import ShepherdProtocol
import ShepherdTestKit

/// Decodes one recorded pi record (or any wire value) from its JSON text.
func decode<T: Decodable>(_ json: String, as type: T.Type = T.self) throws -> T {
    try JSONDecoder().decode(T.self, from: Data(json.utf8))
}

/// A private scratch directory for tests whose unit is a file format, inside the test process's isolation root. Removed by the caller.
func makeTempDirectory() throws -> URL {
    try makeScratchDirectory("shepherd-unit")
}

func posixPermissions(_ url: URL) throws -> Int {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    return ((attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777
}
