import AVFoundation
import UniformTypeIdentifiers

/// Answers AVFoundation's loading requests for one asset from a `RangeLoader`.
///
/// `AVAssetResourceLoadingRequest` isn't `Sendable`, so requests stay on `queue`: they're kept in
/// `requests` and only touched from blocks on `queue`. The async work in between (opening the
/// entry, reading bytes) only passes request IDs and `Data` around.
final class ResourceLoaderDelegate: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "Spool.ResourceLoaderDelegate")

    private let url: URL
    private let store: EntryStore
    /// Identifies this asset to the store, which releases the loader once no asset uses it.
    private let userID = UUID()

    /// Accessed only on `queue`.
    private var requests: [ObjectIdentifier: PendingRequest] = [:]

    private struct PendingRequest {
        var loadingRequest: AVAssetResourceLoadingRequest
        var task: Task<Void, Never>?
    }

    init(url: URL, store: EntryStore) {
        self.url = url
        self.store = store
    }

    deinit {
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

        requests[id] = PendingRequest(loadingRequest: loadingRequest)
        requests[id]?.task = Task { [self] in
            await load(id, wantsContentInfo: wantsContentInfo, dataRequest: dataRequest)
        }
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        requests.removeValue(forKey: ObjectIdentifier(loadingRequest))?.task?.cancel()
    }

    // MARK: - Loading

    private func load(_ id: ObjectIdentifier, wantsContentInfo: Bool, dataRequest: DataRequest?) async {
        do {
            let loader = try await store.loader(for: url, user: userID)
            let metadata = loader.metadata

            if wantsContentInfo {
                let contentType = contentTypeIdentifier(mimeType: metadata.mimeType, url: url)
                await onQueue {
                    guard let info = self.requests[id]?.loadingRequest.contentInformationRequest else { return }
                    info.contentType = contentType
                    info.contentLength = Int64(metadata.contentLength)
                    info.isByteRangeAccessSupported = true
                }
            }

            if let range = dataRequest?.range(contentLength: metadata.contentLength), !range.isEmpty {
                let reader = try await loader.reader(for: range)
                try await withTaskCancellationHandler {
                    for try await chunk in reader {
                        // Waits for each chunk to be handed over before reading the next, so a slow
                        // consumer never makes data pile up in memory.
                        await onQueue { self.requests[id]?.loadingRequest.dataRequest?.respond(with: chunk) }
                    }
                } onCancel: {
                    reader.cancel()
                }
            }

            await onQueue { self.finish(id, error: nil) }
        } catch {
            // A cancelled request was already removed by `didCancel` and must not be finished.
            guard !Task.isCancelled else { return }
            await onQueue { self.finish(id, error: error) }
        }
    }

    /// Runs on `queue`.
    private func finish(_ id: ObjectIdentifier, error: (any Error)?) {
        guard let request = requests.removeValue(forKey: id)?.loadingRequest else { return }
        if let error {
            request.finishLoading(with: error)
        } else {
            request.finishLoading()
        }
    }

    private func onQueue(_ body: @escaping @Sendable () -> Void) async {
        await withCheckedContinuation { continuation in
            queue.async {
                body()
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
