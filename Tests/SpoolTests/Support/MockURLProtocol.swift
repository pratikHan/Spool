import Foundation

/// Answers `URLSession` requests from the `MockServer` registered for the request's host.
///
/// Delivers the body in chunks on a private serial queue, optionally with delays or a dropped
/// connection, and stops as soon as the task is cancelled. That mirrors what the cache's
/// downloader sees from a real network.
final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    private let queue = DispatchQueue(label: "MockURLProtocol")
    /// Accessed only on `queue`.
    private var isFinished = false
    private var server: MockServer?

    override class func canInit(with request: URLRequest) -> Bool {
        MockServer.server(for: request.url) != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url, let server = MockServer.server(for: url) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let reply = server.reply(to: request, url: url, priority: task?.priority)

        queue.asyncAfter(deadline: .now() + reply.responseDelay) { [self] in
            // Cancelled before loading began.
            guard !isFinished else { return }
            self.server = server
            server.connectionOpened()
            client?.urlProtocol(self, didReceive: reply.response, cacheStoragePolicy: .notAllowed)
            sendChunk(of: reply, from: 0)
        }
    }

    override func stopLoading() {
        queue.async { [self] in
            finish()
        }
    }

    /// Runs on `queue`.
    private func sendChunk(of reply: MockServer.Reply, from offset: Int) {
        guard !isFinished else { return }

        let end = min(offset + reply.chunkSize, reply.body.count, reply.failAfterBytes ?? .max)
        if offset < end {
            client?.urlProtocol(self, didLoad: reply.body.subdata(in: offset..<end))
        }

        if end == reply.body.count {
            client?.urlProtocolDidFinishLoading(self)
            finish()
        } else if end == reply.failAfterBytes {
            // Drop the connection after the usual pause, like a real network would.
            queue.asyncAfter(deadline: .now() + reply.chunkDelay) { [self] in
                guard !isFinished else { return }
                client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
                finish()
            }
        } else {
            queue.asyncAfter(deadline: .now() + reply.chunkDelay) { [self] in
                sendChunk(of: reply, from: end)
            }
        }
    }

    /// Runs on `queue`. Safe to call more than once.
    private func finish() {
        guard !isFinished else { return }
        isFinished = true
        server?.connectionClosed()
    }
}
