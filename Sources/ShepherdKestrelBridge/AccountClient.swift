import Foundation

package struct KestrelAccountError: Error {
    package let message: String
}

extension KestrelBridge {
    package static func call(_ request: Request, executable: URL, home: URL,
                             callbacks: AsyncStream<String>? = nil,
                             open: (@MainActor @Sendable (URL) -> Bool)? = nil) async throws -> String? {
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = executable
        process.arguments = [accountArgument]
        process.environment = isolatedEnvironment([homeKey: home.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"], home: home)
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let writer = input.fileHandleForWriting
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else { throw CocoaError(.fileWriteUnknown) }
        try Task.checkCancellation()
        try process.run()
        defer { try? writer.close() }
        try writer.write(contentsOf: line(request))
        return try await withTaskCancellationHandler {
            let relay = Task {
                guard let callbacks else { return }
                for await answer in callbacks {
                    try writer.write(contentsOf: line(Request.callback(answer)))
                }
            }
            defer { relay.cancel() }
            for try await text in output.fileHandleForReading.bytes.lines {
                try Task.checkCancellation()
                switch try JSONDecoder().decode(Reply.self, from: Data(text.utf8)) {
                case .browser(let url):
                    guard url.scheme == "https", let open, await open(url) else { throw CancellationError() }
                case .success(let value): return value
                case .failure(let message): throw KestrelAccountError(message: message)
                }
            }
            throw CocoaError(.fileReadCorruptFile)
        } onCancel: {
            if case .signIn = request { try? writer.close() }
            else if process.isRunning { process.terminate() }
        }
    }
}
