import AVFoundation
import UniformTypeIdentifiers

/// Answers AVFoundation's loading requests for one asset from a `RangeLoader`.
///
/// `AVAssetResourceLoadingRequest` isn't `Sendable`, so requests stay in `PendingRequests` and
/// are only touched on its queue. The async work in between (opening the entry, reading bytes)
/// only passes request IDs and `Data` around.
///
/// AVFoundation doesn't cancel loading requests when an asset is released, so the in-flight work
/// holds the request table rather than the delegate: releasing the asset releases the delegate,
/// and `deinit` cancels whatever is still downloading. Otherwise every video swiped past in a
/// feed would keep downloading.
final class ResourceLoaderDelegate: NSObject, AVAssetResourceLoaderDelegate, Sendable {
    var queue: DispatchQueue { requests.queue }
    /// What this asset's player has received.
    let stats: StatsRecorder

    private let url: URL
    private let store: EntryStore
    /// Identifies this asset to the store, which releases the loader once no asset uses it.
    private let userID = UUID()
    private let requests = PendingRequests()

    /// - Parameter overallStats: Also receives this asset's counts.
    init(url: URL, store: EntryStore, overallStats: StatsRecorder? = nil) {
        self.url = url
        self.store = store
        stats = StatsRecorder(parent: overallStats, speedSource: .served)
    }

    deinit {
        requests.close()
        Task { [store, userID, url] in await store.removeUser(userID, for: url) }
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard loadingRequest.request.url?.originalURL != nil else { return false }

        let id = ObjectIdentifier(loadingRequest)
        let wantsContentInfo = loadingRequest.contentInformationRequest != nil
        let dataRequest = loadingRequest.dataRequest.map(DataRequest.init)
        let context = LoadContext(url: url, store: store, userID: userID, requests: requests, stats: stats)

        requests.add(loadingRequest, id: id)
        requests.setTask(
            Task { await context.load(id, wantsContentInfo: wantsContentInfo, dataRequest: dataRequest) },
            for: id
        )
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        requests.cancel(ObjectIdentifier(loadingRequest))
    }
}

/// Everything a loading request's task needs, deliberately without the delegate.
private struct LoadContext: Sendable {
    var url: URL
    var store: EntryStore
    var userID: UUID
    var requests: PendingRequests
    var stats: StatsRecorder

    func load(_ id: ObjectIdentifier, wantsContentInfo: Bool, dataRequest: DataRequest?) async {
        do {
            let loader = try await requests.loader { try await store.loader(for: url, user: userID) }
            // The asset may have gone away while the entry was opening; don't keep its loader alive.
            guard !requests.isClosed else {
                await store.removeUser(userID, for: url)
                return
            }
            let metadata = loader.metadata

            if wantsContentInfo {
                let contentType = contentTypeIdentifier(mimeType: metadata.mimeType, url: url)
                await requests.onQueue(id) { request in
                    guard let info = request.contentInformationRequest else { return }
                    info.contentType = contentType
                    info.contentLength = Int64(metadata.contentLength)
                    info.isByteRangeAccessSupported = true
                }
            }

            if let range = dataRequest?.range(contentLength: metadata.contentLength), !range.isEmpty {
                let reader = try await loader.reader(for: range, stats: stats)
                try await withTaskCancellationHandler {
                    for try await chunk in reader {
                        // Waits for each chunk to be handed over before reading the next, so a slow
                        // consumer never makes data pile up in memory.
                        await requests.onQueue(id) { $0.dataRequest?.respond(with: chunk) }
                    }
                } onCancel: {
                    reader.cancel()
                }
            }

            await requests.finish(id, error: nil)
        } catch {
            // A cancelled request was already removed and must not be finished.
            guard !Task.isCancelled else { return }
            store.log(.error, "Couldn't load \(url.logDescription) for the player: \(error)")
            await requests.finish(id, error: error)
        }
    }
}

/// The loading requests in flight for one asset. Everything except `isClosed` is confined to `queue`.
private final class PendingRequests: @unchecked Sendable {
    let queue = DispatchQueue(label: "Spool.ResourceLoaderDelegate")

    private struct Entry {
        var request: AVAssetResourceLoadingRequest
        var task: Task<Void, Never>?
    }

    /// Accessed only on `queue`.
    private var entries: [ObjectIdentifier: Entry] = [:]
    private let closed = LockedValue(false)
    private let cachedLoader = LockedValue<RangeLoader?>(nil)

    /// Whether the asset has been released.
    var isClosed: Bool { closed.withLock { $0 } }

    /// The asset's loader: the first one `make` returns, reused for every later request.
    ///
    /// If the cache entry is removed or rebuilt while the asset plays, the store hands out a new
    /// loader, but this asset keeps the bytes it started with rather than mixing two versions of
    /// the file.
    func loader(orMake make: @Sendable () async throws -> RangeLoader) async throws -> RangeLoader {
        if let loader = cachedLoader.withLock({ $0 }) {
            return loader
        }
        let loader = try await make()
        return cachedLoader.withLock { cached in
            if let cached { return cached }
            cached = loader
            return loader
        }
    }

    /// Runs on `queue`.
    func add(_ request: AVAssetResourceLoadingRequest, id: ObjectIdentifier) {
        entries[id] = Entry(request: request)
    }

    /// Runs on `queue`.
    func setTask(_ task: Task<Void, Never>, for id: ObjectIdentifier) {
        entries[id]?.task = task
    }

    /// Runs on `queue`.
    func cancel(_ id: ObjectIdentifier) {
        entries.removeValue(forKey: id)?.task?.cancel()
    }

    /// Cancels every request, from any thread. Called when the asset is released.
    func close() {
        closed.withLock { $0 = true }
        queue.async { [self] in
            for entry in entries.values {
                entry.task?.cancel()
            }
            entries.removeAll()
        }
    }

    /// Runs `body` on `queue` with request `id`, if it's still pending.
    func onQueue(_ id: ObjectIdentifier, _ body: @escaping @Sendable (AVAssetResourceLoadingRequest) -> Void) async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                if let request = entries[id]?.request {
                    body(request)
                }
                continuation.resume()
            }
        }
    }

    func finish(_ id: ObjectIdentifier, error: (any Error)?) async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                if let request = entries.removeValue(forKey: id)?.request {
                    if let error {
                        request.finishLoading(with: error)
                    } else {
                        request.finishLoading()
                    }
                }
                continuation.resume()
            }
        }
    }
}

/// The `Sendable` parts of an `AVAssetResourceLoadingDataRequest`.
struct DataRequest: Sendable {
    var currentOffset: Int
    var requestedOffset: Int
    var requestedLength: Int
    var toEndOfResource: Bool

    init(_ request: AVAssetResourceLoadingDataRequest) {
        currentOffset = Int(request.currentOffset)
        requestedOffset = Int(request.requestedOffset)
        requestedLength = request.requestedLength
        toEndOfResource = request.requestsAllDataToEndOfResource
    }

    init(currentOffset: Int, requestedOffset: Int, requestedLength: Int, toEndOfResource: Bool) {
        self.currentOffset = currentOffset
        self.requestedOffset = requestedOffset
        self.requestedLength = requestedLength
        self.toEndOfResource = toEndOfResource
    }

    /// The bytes still to deliver, clamped to the file.
    func range(contentLength: Int) -> Range<Int> {
        let end = toEndOfResource ? contentLength : min(requestedOffset + requestedLength, contentLength)
        let start = min(max(currentOffset, requestedOffset), end)
        return start..<end
    }
}

/// The UTI AVFoundation expects for the content information request.
///
/// Servers often send a generic MIME type such as `application/octet-stream`, which maps to
/// `public.data` and makes playback fail, so non-audiovisual types fall back to the URL's
/// file extension and then to MPEG-4.
func contentTypeIdentifier(mimeType: String?, url: URL) -> String {
    if let mimeType, let type = UTType(mimeType: mimeType), type.conforms(to: .audiovisualContent) {
        return type.identifier
    }
    if let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .audiovisualContent) {
        return type.identifier
    }
    return UTType.mpeg4Movie.identifier
}
