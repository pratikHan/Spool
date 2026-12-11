import Foundation

@testable import Spool

/// What a data task received, chunk by chunk.
struct FetchResult: Sendable {
    var response: HTTPURLResponse?
    var chunks: [Data] = []
    var error: URLError?

    var body: Data { chunks.reduce(into: Data()) { $0.append($1) } }
    var status: Int? { response?.statusCode }

    func header(_ name: String) -> String? { response?.value(forHTTPHeaderField: name) }
}

/// Runs `request` as a data task, keeping each `didReceive` chunk separate.
///
/// With `cancelAfterBytes`, cancels the task once at least that many body bytes have arrived.
func fetch(_ request: URLRequest, using session: URLSession, cancelAfterBytes: Int? = nil) async -> FetchResult {
    await withCheckedContinuation { continuation in
        let task = session.dataTask(with: request)
        task.delegate = ChunkCollector(cancelAfterBytes: cancelAfterBytes, continuation: continuation)
        task.resume()
    }
}

func fetch(_ url: URL, range: String? = nil, using session: URLSession) async -> FetchResult {
    var request = URLRequest(url: url)
    request.setValue(range, forHTTPHeaderField: "Range")
    return await fetch(request, using: session)
}

private final class ChunkCollector: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let cancelAfterBytes: Int?
    private let result = LockedValue(FetchResult())
    private let continuation: CheckedContinuation<FetchResult, Never>

    init(cancelAfterBytes: Int?, continuation: CheckedContinuation<FetchResult, Never>) {
        self.cancelAfterBytes = cancelAfterBytes
        self.continuation = continuation
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        result.withLock { $0.response = response as? HTTPURLResponse }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let received = result.withLock {
            $0.chunks.append(data)
            return $0.body.count
        }
        if let cancelAfterBytes, received >= cancelAfterBytes {
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let final = result.withLock {
            $0.error = error as? URLError
            return $0
        }
        continuation.resume(returning: final)
    }
}

/// Deterministic bytes that differ at nearby offsets, so off-by-one mistakes show up.
func makeTestBytes(_ count: Int) -> Data {
    Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8) })
}

/// Polls `condition` until it's true or `timeout` passes.
///
/// The default is generous on purpose: it only costs time when a test is failing anyway, and CI
/// machines can stall for many seconds when the whole suite runs in parallel.
func eventually(timeout: TimeInterval = 10, _ condition: () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return await condition()
}

struct TimeoutError: Error {}

/// Runs `operation`, but throws `TimeoutError` if it takes longer than `seconds`.
///
/// AVFoundation can wait forever when a resource loader answers wrongly (e.g. a bad content
/// length) and doesn't always respond to cancellation, so this returns without waiting for
/// `operation` to stop. A task group couldn't: it waits for every child before returning.
func withTimeout<T: Sendable>(
    _ seconds: TimeInterval = 120,
    _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    let resumed = LockedValue(false)
    return try await withCheckedThrowingContinuation { continuation in
        @Sendable func resume(_ result: Result<T, any Error>) {
            let isFirst = resumed.withLock { wasResumed in
                defer { wasResumed = true }
                return !wasResumed
            }
            if isFirst { continuation.resume(with: result) }
        }
        let work = Task {
            do {
                resume(.success(try await operation()))
            } catch {
                resume(.failure(error))
            }
        }
        Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            work.cancel()
            resume(.failure(TimeoutError()))
        }
    }
}
