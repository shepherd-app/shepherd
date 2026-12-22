import CryptoKit
import Foundation

/// A verified entry in the private catalog, not a request to run an arbitrary URL.
public struct HarnessRelease: Identifiable, Sendable, Equatable, Decodable {
    public let id, version, notes: String
    public let bytes: Int
    let api: Int
    let archive, sha256: String

    static func supports(_ id: String) -> Bool { id == "pi" || id == "kestrel" || id == "muse" }

    static func versionNumbers(_ value: String) -> [Int]? {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var numbers = [Int]()
        for part in parts {
            guard let number = Int(part), number >= 0, String(number) == part else { return nil }
            numbers.append(number)
        }
        return numbers
    }
}

enum HarnessFailure: LocalizedError {
    case endpoint, download, signature, manifest, changed, digest, archive, layout, busy, rollbackUnavailable

    var errorDescription: String? {
        switch self {
        case .endpoint: "The test catalog must use HTTP on 127.0.0.1."
        case .download: "The harness download failed or exceeded its size limit."
        case .signature: "The harness catalog signature could not be verified."
        case .manifest: "The harness catalog is invalid or unsupported."
        case .changed: "The catalog changed. Check for updates again."
        case .digest: "The harness download did not match the signed catalog."
        case .archive: "The harness archive is unsafe or could not be unpacked."
        case .layout: "The harness installation is missing required files or contains unsafe paths."
        case .busy: "Another installation is in progress. Try again when it finishes."
        case .rollbackUnavailable: "There is no previous harness version to restore."
        }
    }
}

struct HarnessCatalog: Decodable {
    private struct Envelope: Decodable { let payload, signature: Data }
    private let format: Int
    private let releases: [HarnessRelease]

    static func verify(_ data: Data, key: Data) throws -> [HarnessRelease] {
        let decoder = JSONDecoder()
        guard let envelope = try? decoder.decode(Envelope.self, from: data),
              let signer = try? Curve25519.Signing.PublicKey(rawRepresentation: key),
              signer.isValidSignature(envelope.signature, for: envelope.payload) else { throw HarnessFailure.signature }
        guard let catalog = try? decoder.decode(Self.self, from: envelope.payload), catalog.format == 1 else {
            throw HarnessFailure.manifest
        }
        var latest = [String: HarnessRelease]()
        var seen = Set<String>()
        for release in catalog.releases where release.api == 1 {
            guard release.id != "muse", HarnessRelease.supports(release.id), let version = HarnessRelease.versionNumbers(release.version),
                  seen.insert("\(release.id)/\(release.version)").inserted,
                  (1...(256 << 20)).contains(release.bytes),
                  release.archive.wholeMatch(of: #/[a-zA-Z0-9][a-zA-Z0-9._-]{0,240}\.zip/#) != nil,
                  release.sha256.wholeMatch(of: #/[A-Fa-f0-9]{64}/#) != nil else { throw HarnessFailure.manifest }
            if let current = latest[release.id], let numbers = HarnessRelease.versionNumbers(current.version),
               !numbers.lexicographicallyPrecedes(version) { continue }
            latest[release.id] = release
        }
        return latest.values.sorted { $0.id < $1.id }
    }
}

/// One request and a serial delegate queue per download. Stop on the first excess chunk,
/// including when the server omits Content-Length. Never follow a redirect or use credentials.
private final class HarnessDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let limit: Int
    private let result: AsyncThrowingStream<Data, Error>.Continuation
    private var body = Data()
    private var refused = false

    init(limit: Int, result: AsyncThrowingStream<Data, Error>.Continuation) {
        self.limit = limit
        self.result = result
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        refused = (response as? HTTPURLResponse)?.statusCode != 200 || response.expectedContentLength > limit
        completionHandler(refused ? .cancel : .allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !refused, data.count <= limit - body.count else {
            refused = true
            dataTask.cancel()
            return
        }
        body.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if refused || error != nil { result.finish(throwing: HarnessFailure.download) }
        else {
            result.yield(body)
            result.finish()
        }
    }
}

extension HarnessCatalog {
    static func fetch(_ url: URL, limit: Int) async throws -> Data {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: true), parts.scheme == "http",
              parts.percentEncodedHost == "127.0.0.1", parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil else { throw HarnessFailure.endpoint }
        return try await download(url, limit: limit)
    }

    static func fetchMuse(_ url: URL, limit: Int) async throws -> Data {
        guard url.absoluteString == "https://api.meta.ai/muse-code/channels/muse-stable" || MuseDistribution.validDownload(url)
        else { throw MuseDistribution.Failure.release }
        return try await download(url, limit: limit)
    }

    private static func download(_ url: URL, limit: Int) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = limit > 256 << 20 ? 900 : 120
        let (responses, result) = AsyncThrowingStream<Data, Error>.makeStream()
        let delegate = HarnessDownload(limit: limit, result: result)
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url.absoluteURL)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        try Task.checkCancellation()
        session.dataTask(with: request).resume()
        for try await response in responses { return response }
        throw CancellationError()
    }
}
