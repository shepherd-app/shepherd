import Foundation

/// A gzipped tar written byte by byte, so a test can make any archive an install must refuse: a name that climbs out, an
/// absolute one, a link, a size it doesn't hold.
public enum TestTar {
    public struct Entry: Sendable {
        public var name: String
        public var data: Data
        /// `0` a file, `1` a hard link, `2` a symbolic link, `5` a folder.
        public var type: Character
        public var link: String
        /// The size the header claims, when it isn't the data's.
        public var claimedSize: Int?
        /// Where the header says the name's folders are, as long names have it.
        public var prefix: String
        /// Its permissions, in octal.
        public var mode: String

        public init(_ name: String, _ data: Data = Data(), type: Character = "0", link: String = "", claimedSize: Int? = nil, prefix: String = "",
                    mode: String = "0000755") {
            self.name = name
            self.data = data
            self.type = type
            self.link = link
            self.claimedSize = claimedSize
            self.prefix = prefix
            self.mode = mode
        }
    }

    public static func make(_ entries: [Entry]) -> Data {
        var tar = Data()
        for entry in entries {
            tar.append(header(entry))
            tar.append(entry.data)
            tar.append(Data(count: (512 - entry.data.count % 512) % 512))
        }
        tar.append(Data(count: 1024))
        return gzip(tar)
    }

    public static func gzip(_ data: Data) -> Data {
        // Foundation's zlib is raw DEFLATE, as gzip holds it.
        let body = (try? (data as NSData).compressed(using: .zlib)) as Data? ?? Data()
        func le32(_ value: UInt32) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        // Flag 8: the original name follows the header.
        return Data([0x1f, 0x8b, 8, 8, 0, 0, 0, 0, 0, 3]) + Data("cli.tar\0".utf8) + body + le32(TestZip.crc32(data)) + le32(UInt32(data.count))
    }

    private static func header(_ entry: Entry) -> Data {
        var block = [UInt8](repeating: 0, count: 512)
        func put(_ text: String, at start: Int) { block.replaceSubrange(start..<start + text.utf8.count, with: Array(text.utf8)) }
        func octal(_ value: Int, _ digits: Int) -> String {
            let text = String(value, radix: 8)
            return String(repeating: "0", count: digits - text.count) + text
        }
        put(entry.name, at: 0)
        put(entry.mode, at: 100)
        put(octal(entry.claimedSize ?? entry.data.count, 11), at: 124)
        put("        ", at: 148)
        put(String(entry.type), at: 156)
        put(entry.link, at: 157)
        put("ustar\u{0}00", at: 257)
        put(entry.prefix, at: 345)
        put(octal(block.reduce(0) { $0 + Int($1) }, 6) + "\0 ", at: 148)
        return Data(block)
    }
}
