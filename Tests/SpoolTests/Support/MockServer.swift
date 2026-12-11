import Foundation

/// An in-process HTTP server for tests, reached through `MockURLProtocol`.
///
/// Each server gets a unique host, so tests running in parallel never see each other's
/// resources or requests. Use `makeConfiguration()` for the `URLSession` under test.
///
/// ```swift
/// let server = MockServer()
/// server[path: "/video.mp4"] = .init(data: videoBytes, chunkDelay: 0.01)
/// let session = URLSession(configuration: MockServer.makeConfiguration())
/// // requests to server.url("/video.mp4") are answered by `server`
/// ```
final class MockServer: @unchecked Sendable {
    struct Resource: Sendable {
        var data: Data
        var mimeType = "video/mp4"
        var eTag: String? = "\"1\""
        var lastModified: String? = "Wed, 09 Dec 2026 10:00:00 GMT"
        /// When false, the server ignores `Range` and always sends the whole file with `200`.
        var supportsRanges = true
        /// Bytes per `didLoad` call. URLSession may merge chunks that arrive close together.
        var chunkSize = 64 * 1024
        /// Pause before each chunk, in seconds.
        var chunkDelay: TimeInterval = 0
        /// Pause before the response headers, like server latency (time to first byte).
        var responseDelay: TimeInterval = 0
        /// Fails with `URLError(.networkConnectionLost)` after sending this many body bytes.
        var failAfterBytes: Int?
        /// Replies with this status and an empty body instead of serving the file (e.g. 403, 404).
        var forcedStatusCode: Int?
    }

    struct RecordedRequest: Sendable {
        var method: String
        var url: URL
        var headers: [String: String]

        /// Header lookup is case-insensitive, like HTTP.
        func header(_ name: String) -> String? {
            headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
        }
    }

    struct Reply {
        var response: HTTPURLResponse
        var body: Data
        var chunkSize: Int
        var chunkDelay: TimeInterval
        var responseDelay: TimeInterval
        var failAfterBytes: Int?
    }

    let host = "\(UUID().uuidString.lowercased()).mock.test"

    private let lock = NSLock()
    private var resources: [String: Resource] = [:]
    private var recorded: [RecordedRequest] = []
    private var connections = 0

    init() {
        Self.registry.withLock { $0[host] = WeakServer(server: self) }
    }

    deinit {
        Self.registry.withLock { $0[host] = nil }
    }

    static func makeConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return configuration
    }

    func url(_ path: String) -> URL {
        guard let url = URL(string: "https://\(host)\(path)") else { preconditionFailure("Invalid path \(path)") }
        return url
    }

    subscript(path path: String) -> Resource? {
        get { lock.withLock { resources[path] } }
        set { lock.withLock { resources[path] = newValue } }
    }

    /// Every request received so far, in order.
    var requests: [RecordedRequest] { lock.withLock { recorded } }

    func clearRequests() { lock.withLock { recorded.removeAll() } }

    /// Requests whose loading has started and not yet finished, failed or been cancelled.
    var openConnections: Int { lock.withLock { connections } }

    // MARK: - Used by MockURLProtocol

    static func server(for url: URL?) -> MockServer? {
        guard let host = url?.host else { return nil }
        return registry.withLock { $0[host]?.server }
    }

    func connectionOpened() { lock.withLock { connections += 1 } }
    func connectionClosed() { lock.withLock { connections -= 1 } }

    func reply(to request: URLRequest, url: URL) -> Reply {
        let method = request.httpMethod ?? "GET"
        let resource = lock.withLock {
            recorded.append(RecordedRequest(method: method, url: url, headers: request.allHTTPHeaderFields ?? [:]))
            return resources[url.path]
        }

        guard let resource else {
            return Reply(status: 404, url: url, headers: [:], body: Data())
        }
        if let status = resource.forcedStatusCode {
            return Reply(status: status, url: url, headers: [:], body: Data())
        }

        var headers = ["Content-Type": resource.mimeType]
        headers["ETag"] = resource.eTag
        headers["Last-Modified"] = resource.lastModified
        headers["Accept-Ranges"] = resource.supportsRanges ? "bytes" : "none"

        let total = resource.data.count
        var status = 200
        var body = resource.data

        if resource.supportsRanges, let rangeHeader = request.value(forHTTPHeaderField: "Range"),
            Self.ifRangeMatches(request.value(forHTTPHeaderField: "If-Range"), resource)
        {
            switch ByteRangeHeader.parse(rangeHeader, length: total) {
            case .whole:
                break
            case .partial(let range):
                status = 206
                body = resource.data.subdata(in: range)
                headers["Content-Range"] = "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(total)"
            case .unsatisfiable:
                headers["Content-Range"] = "bytes */\(total)"
                return Reply(status: 416, url: url, headers: headers, body: Data())
            }
        }

        headers["Content-Length"] = String(body.count)
        if method == "HEAD" {
            body = Data()
        }
        var reply = Reply(status: status, url: url, headers: headers, body: body)
        reply.chunkSize = resource.chunkSize
        reply.chunkDelay = resource.chunkDelay
        reply.responseDelay = resource.responseDelay
        reply.failAfterBytes = resource.failAfterBytes
        return reply
    }

    /// `If-Range` holds either an ETag or a date. If it no longer matches, the range is ignored
    /// and the whole (changed) file is sent with `200`.
    private static func ifRangeMatches(_ ifRange: String?, _ resource: Resource) -> Bool {
        guard let ifRange else { return true }
        return ifRange == resource.eTag || ifRange == resource.lastModified
    }

    // MARK: - Registry

    private struct WeakServer {
        weak var server: MockServer?
    }

    private static let registry = LockedValue<[String: WeakServer]>([:])
}

extension MockServer.Reply {
    init(status: Int, url: URL, headers: [String: String], body: Data) {
        var headers = headers
        headers["Content-Length"] = headers["Content-Length"] ?? String(body.count)
        guard
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)
        else { preconditionFailure("Invalid response for \(url)") }
        self.init(
            response: response,
            body: body,
            chunkSize: 64 * 1024,
            chunkDelay: 0,
            responseDelay: 0,
            failAfterBytes: nil
        )
    }
}

/// Parses a single-range `Range` header (RFC 9110 §14.1.2) into a half-open range.
enum ByteRangeHeader: Equatable {
    /// No usable range: send the whole file, as servers may for syntax they don't support.
    case whole
    case partial(Range<Int>)
    case unsatisfiable

    static func parse(_ header: String, length: Int) -> ByteRangeHeader {
        guard header.hasPrefix("bytes="), !header.contains(",") else { return .whole }
        let spec = header.dropFirst("bytes=".count)
        guard let dash = spec.firstIndex(of: "-") else { return .whole }
        let first = spec[..<dash]
        let last = spec[spec.index(after: dash)...]

        if first.isEmpty {
            // "bytes=-500": the final 500 bytes.
            guard let suffix = Int(last) else { return .whole }
            guard suffix > 0, length > 0 else { return .unsatisfiable }
            return .partial(max(0, length - suffix)..<length)
        }

        guard let start = Int(first) else { return .whole }
        // HTTP ranges are inclusive: "bytes=0-99" is 100 bytes, 0..<100.
        let end: Int
        if last.isEmpty {
            end = length
        } else if let inclusiveEnd = Int(last), inclusiveEnd >= start {
            end = min(inclusiveEnd + 1, length)
        } else {
            return .whole
        }
        guard start < length else { return .unsatisfiable }
        return .partial(start..<end)
    }
}

/// A value guarded by a lock, for state shared across threads in test support code.
final class LockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func withLock<Result>(_ body: (inout Value) throws -> Result) rethrows -> Result {
        try lock.withLock { try body(&value) }
    }
}
