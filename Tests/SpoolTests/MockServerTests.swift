import Foundation
import Testing

/// Tests for the test server itself, so later downloader tests can trust it.
struct MockServerTests {
    let server = MockServer()
    let session = URLSession(configuration: MockServer.makeConfiguration())
    let video = makeTestBytes(1000)

    init() {
        server[path: "/video.mp4"] = .init(data: video)
    }

    // MARK: Whole file and ranges

    @Test func servesWholeFile() async {
        let result = await fetch(server.url("/video.mp4"), using: session)

        #expect(result.status == 200)
        #expect(result.body == video)
        #expect(result.header("Content-Type") == "video/mp4")
        #expect(result.header("Content-Length") == "1000")
        #expect(result.header("Accept-Ranges") == "bytes")
        #expect(result.header("ETag") == "\"1\"")
    }

    @Test(arguments: [
        ("bytes=0-99", 0..<100),
        ("bytes=990-999", 990..<1000),
        ("bytes=100-", 100..<1000),
        ("bytes=-50", 950..<1000),
        ("bytes=900-5000", 900..<1000),  // end clamped to the file
    ])
    func servesRange(header: String, expected: Range<Int>) async {
        let result = await fetch(server.url("/video.mp4"), range: header, using: session)

        #expect(result.status == 206)
        #expect(result.body == video[expected])
        #expect(result.header("Content-Range") == "bytes \(expected.lowerBound)-\(expected.upperBound - 1)/1000")
        #expect(result.header("Content-Length") == String(expected.count))
    }

    @Test func rangePastEndIsUnsatisfiable() async {
        let result = await fetch(server.url("/video.mp4"), range: "bytes=1000-", using: session)

        #expect(result.status == 416)
        #expect(result.header("Content-Range") == "bytes */1000")
        #expect(result.body.isEmpty)
    }

    @Test func serverWithoutRangeSupportSendsWholeFile() async {
        server[path: "/video.mp4"]?.supportsRanges = false
        let result = await fetch(server.url("/video.mp4"), range: "bytes=100-199", using: session)

        #expect(result.status == 200)
        #expect(result.body == video)
        #expect(result.header("Accept-Ranges") == "none")
        #expect(result.header("Content-Range") == nil)
    }

    @Test func ifRangeWithStaleETagSendsWholeFile() async {
        var request = URLRequest(url: server.url("/video.mp4"))
        request.setValue("bytes=100-199", forHTTPHeaderField: "Range")
        request.setValue("\"1\"", forHTTPHeaderField: "If-Range")
        #expect(await fetch(request, using: session).status == 206)

        // The file changes on the server.
        let newVideo = makeTestBytes(1200).reversed()
        server[path: "/video.mp4"]?.data = Data(newVideo)
        server[path: "/video.mp4"]?.eTag = "\"2\""

        let result = await fetch(request, using: session)
        #expect(result.status == 200)
        #expect(result.body == Data(newVideo))
        #expect(result.header("ETag") == "\"2\"")
    }

    @Test func headReturnsHeadersOnly() async {
        var request = URLRequest(url: server.url("/video.mp4"))
        request.httpMethod = "HEAD"
        let result = await fetch(request, using: session)

        #expect(result.status == 200)
        #expect(result.header("Content-Length") == "1000")
        #expect(result.body.isEmpty)
    }

    @Test func errorStatuses() async {
        server[path: "/expired.mp4"] = .init(data: video, forcedStatusCode: 403)

        let forbidden = await fetch(server.url("/expired.mp4"), using: session)
        #expect(forbidden.status == 403)
        #expect(forbidden.body.isEmpty)
        #expect(await fetch(server.url("/missing.mp4"), using: session).status == 404)
    }

    // MARK: Delivery

    /// URLSession merges chunks that arrive close together (four back-to-back 300-byte chunks
    /// arrive as one 1000-byte callback), so only incremental delivery is checked, not chunk sizes.
    @Test func streamsSlowBodyIncrementally() async {
        server[path: "/video.mp4"]?.chunkSize = 250
        server[path: "/video.mp4"]?.chunkDelay = 0.02
        let result = await fetch(server.url("/video.mp4"), using: session)

        #expect(result.chunks.count > 1)
        #expect(result.body == video)
    }

    /// If the failure follows the data immediately, URLSession can drop bytes it buffered but hadn't
    /// delivered yet. A real connection drops some time after the last bytes, which the delay models.
    @Test func droppedConnectionFailsAfterPartialBody() async {
        server[path: "/video.mp4"]?.chunkSize = 100
        server[path: "/video.mp4"]?.chunkDelay = 0.02
        server[path: "/video.mp4"]?.failAfterBytes = 250
        let result = await fetch(server.url("/video.mp4"), using: session)

        #expect(result.error?.code == .networkConnectionLost)
        #expect(result.body == video[0..<250])
        #expect(await eventually { server.openConnections == 0 })
    }

    @Test func cancellationStopsDelivery() async {
        server[path: "/video.mp4"]?.chunkSize = 100
        server[path: "/video.mp4"]?.chunkDelay = 0.01
        let result = await fetch(URLRequest(url: server.url("/video.mp4")), using: session, cancelAfterBytes: 300)

        #expect(result.error?.code == .cancelled)
        #expect(result.body.count < video.count)
        #expect(await eventually { server.openConnections == 0 })
    }

    // MARK: Bookkeeping

    @Test func recordsRequests() async {
        _ = await fetch(server.url("/video.mp4"), range: "bytes=0-1", using: session)
        _ = await fetch(server.url("/video.mp4"), range: "bytes=500-", using: session)

        let requests = server.requests
        #expect(requests.map(\.method) == ["GET", "GET"])
        #expect(requests.map { $0.header("range") } == ["bytes=0-1", "bytes=500-"])
        #expect(requests.allSatisfy { $0.url == server.url("/video.mp4") })
    }

    @Test func serversAreIsolated() async {
        let other = MockServer()
        other[path: "/video.mp4"] = .init(data: makeTestBytes(10))

        #expect(await fetch(other.url("/video.mp4"), using: session).body.count == 10)
        #expect(await fetch(server.url("/video.mp4"), using: session).body.count == 1000)
        #expect(other.requests.count == 1)
        #expect(server.requests.count == 1)
    }
}

struct ByteRangeHeaderTests {
    @Test(arguments: [
        ("bytes=0-0", ByteRangeHeader.partial(0..<1)),
        ("bytes=10-19", .partial(10..<20)),
        ("bytes=10-", .partial(10..<100)),
        ("bytes=-10", .partial(90..<100)),
        ("bytes=-1000", .partial(0..<100)),  // suffix longer than the file
        ("bytes=50-5000", .partial(50..<100)),
        ("bytes=100-", .unsatisfiable),
        ("bytes=-0", .unsatisfiable),
        ("bytes=20-10", .whole),  // invalid: end before start
        ("bytes=0-9,20-29", .whole),  // multiple ranges aren't supported
        ("items=0-9", .whole),
        ("bytes=abc", .whole),
    ])
    func parse(header: String, expected: ByteRangeHeader) {
        #expect(ByteRangeHeader.parse(header, length: 100) == expected)
    }
}
