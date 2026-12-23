import Darwin
import Foundation
import ShepherdProtocol

// The socket plumbing of the checks' fake hosts. What each host accepts and answers is its own.

/// A TCP listener on a free loopback port.
func loopbackListen(backlog: Int32) -> (fd: Int32, port: UInt16) {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    precondition(fd >= 0 && bound == 0 && listen(fd, backlog) == 0)
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
    }
    return (fd, UInt16(bigEndian: address.sin_port))
}

/// The next line on `fd`, without its newline.
func loopbackReadLine(_ fd: Int32) throws -> Data {
    var line = Data()
    var byte: UInt8 = 0
    while Darwin.read(fd, &byte, 1) == 1 {
        if byte == 10 { return line }
        line.append(byte)
    }
    throw CocoaError(.fileReadUnknown)
}

/// Writes `reply` whole, holding `lock` so that two threads' replies don't interleave.
func loopbackWrite(_ fd: Int32, _ reply: RemoteReply, lock: NSLock) throws {
    let data = try NDJSON.encode(reply)
    let written = lock.withLock { data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, data.count) } }
    guard written == data.count else { throw CocoaError(.fileWriteUnknown) }
}
