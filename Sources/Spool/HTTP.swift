import Foundation

enum DownloadError: Error, Equatable {
    /// The server replied with a status Spool can't use (e.g. 403, 404, 416).
    case httpStatus(Int)
    /// The file on the server no longer matches the cached one (different `ETag` or length).
    case resourceChanged
    /// The response is missing information or contradicts the request.
    case invalidResponse(String)
}

enum HTTPEvent: Sendable {
    case response(HTTPURLResponse)
    case data(Data)
}

/// Runs `request` and yields its response and body chunks as they arrive.
///
/// Ending the iteration early (break, return, or cancelling the consuming task) cancels the
/// underlying data task. Chunk sizes are whatever URLSession delivers; it merges chunks that
/// arrive close together, so callers must not depend on them.
func httpEvents(
    for request: URLRequest,
    using session: URLSession,
    priority: Float = URLSessionTask.defaultPriority
) -> AsyncThrowingStream<HTTPEvent, any Error> {
    AsyncThrowingStream { continuation in
        let task = session.dataTask(with: request)
        task.priority = priority
        task.delegate = StreamingDelegate(continuation: continuation)
        continuation.onTermination = { _ in task.cancel() }
        task.resume()
    }
}

private final class StreamingDelegate: NSObject, URLSessionDataDelegate, Sendable {
    let continuation: AsyncThrowingStream<HTTPEvent, any Error>.Continuation

    init(continuation: AsyncThrowingStream<HTTPEvent, any Error>.Continuation) {
        self.continuation = continuation
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let response = response as? HTTPURLResponse else {
            continuation.finish(throwing: DownloadError.invalidResponse("Not an HTTP response"))
            completionHandler(.cancel)
            return
        }
        continuation.yield(.response(response))
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        continuation.yield(.data(data))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        continuation.finish(throwing: error)
    }
}

/// A parsed `Content-Range: bytes 100-199/1000` header, as a half-open range.
struct ContentRange: Equatable {
    var range: Range<Int>
    var total: Int

    init(range: Range<Int>, total: Int) {
        self.range = range
        self.total = total
    }

    /// Accepts only the satisfied form with a known total; `*` totals and `bytes */1000` return nil.
    init?(_ header: String) {
        let parts = header.split(separator: " ")
        guard parts.count == 2, parts[0] == "bytes" else { return nil }
        let rangeAndTotal = parts[1].split(separator: "/")
        guard rangeAndTotal.count == 2, let total = Int(rangeAndTotal[1]) else { return nil }
        let bounds = rangeAndTotal[0].split(separator: "-")
        guard bounds.count == 2, let first = Int(bounds[0]), let last = Int(bounds[1]),
            first >= 0, first <= last, last < total
        else { return nil }
        // HTTP ranges are inclusive: "bytes 100-199" is 100..<200.
        self.init(range: first..<(last + 1), total: total)
    }
}

/// What a metadata probe learned, plus the bytes it received on the way.
struct Probe: Sendable {
    var metadata: CacheEntryMetadata
    /// The start of the file (the first two bytes), when the server honoured the range.
    /// Worth caching: AVFoundation's first data request is for exactly these bytes.
    var firstBytes: Data
}

/// Learns a resource's length, type and validators without downloading it.
///
/// Requests the first two bytes. If the server ignores `Range` and starts sending the whole file,
/// the request is cancelled as soon as the headers arrive.
func fetchMetadata(for url: URL, using session: URLSession, now: Date = .now) async throws -> Probe {
    var request = URLRequest(url: url)
    request.setValue("bytes=0-1", forHTTPHeaderField: "Range")

    var probe: Probe?
    var expectedBytes = 0
    for try await event in httpEvents(for: request, using: session) {
        switch event {
        case .response(let response):
            let contentLength: Int
            switch response.statusCode {
            case 206:
                guard let header = response.value(forHTTPHeaderField: "Content-Range"),
                    let contentRange = ContentRange(header), contentRange.range.lowerBound == 0
                else { throw DownloadError.invalidResponse("Missing or invalid Content-Range") }
                contentLength = contentRange.total
                expectedBytes = contentRange.range.count
            case 200:
                guard response.expectedContentLength >= 0 else {
                    throw DownloadError.invalidResponse("Unknown content length")
                }
                contentLength = Int(response.expectedContentLength)
            default:
                throw DownloadError.httpStatus(response.statusCode)
            }
            probe = Probe(
                metadata: CacheEntryMetadata(
                    contentLength: contentLength,
                    mimeType: response.mimeType,
                    eTag: response.value(forHTTPHeaderField: "ETag"),
                    lastModified: response.value(forHTTPHeaderField: "Last-Modified"),
                    validatedAt: now,
                    lastAccessedAt: now
                ),
                firstBytes: Data()
            )
        case .data(let data):
            guard var current = probe else { throw DownloadError.invalidResponse("Data before response") }
            current.firstBytes.append(data.prefix(expectedBytes - current.firstBytes.count))
            probe = current
        }

        // Returning ends the iteration, which cancels the request if the body isn't finished.
        if let probe, probe.firstBytes.count == expectedBytes {
            return probe
        }
    }
    throw DownloadError.invalidResponse("Response ended early")
}
