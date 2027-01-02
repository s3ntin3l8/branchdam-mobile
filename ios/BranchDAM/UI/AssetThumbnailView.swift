import Photos
import SwiftUI

/// Bridges PhotoKit callback-based requests to Swift concurrency with a
/// lock-protected single-resume continuation guard and task-cancellation
/// propagation to PhotoKit's cancel API.
enum PhotoKitRequest {
    private final class State<RequestID: Equatable & Sendable, Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Value?, Never>?
        private var requestID: RequestID?
        private var cancelled = false
        private var completed = false

        /// Registers the continuation unless cancellation already landed.
        /// Returns `false` if already cancelled (caller must resume with `nil`
        /// and skip starting the request).
        func register(_ continuation: CheckedContinuation<Value?, Never>) -> Bool {
            lock.withLock {
                if cancelled { return false }
                self.continuation = continuation
                return true
            }
        }

        /// Records the request ID returned by `start`. Returns the ID if the
        /// request should be cancelled immediately because cancellation arrived
        /// while `start` was running (before the request completed).
        func recordRequestID(_ id: RequestID, invalidID: RequestID) -> RequestID? {
            lock.withLock {
                guard !completed, id != invalidID else { return nil }
                if cancelled {
                    return id
                }
                requestID = id
                return nil
            }
        }

        /// Claims the continuation for the first completion callback.
        /// Subsequent callbacks receive `nil` and are ignored.
        func takeContinuationForCompletion() -> CheckedContinuation<Value?, Never>? {
            lock.withLock {
                guard let cont = continuation else { return nil }
                continuation = nil
                completed = true
                requestID = nil
                return cont
            }
        }

        /// Marks the request cancelled and returns any continuation to resume
        /// with `nil` and any active request ID to cancel.
        func cancel() -> (continuation: CheckedContinuation<Value?, Never>?, requestID: RequestID?) {
            lock.withLock {
                cancelled = true
                let cont = continuation
                continuation = nil
                let id = completed ? nil : requestID
                requestID = nil
                return (cont, id)
            }
        }
    }

    static func perform<RequestID: Equatable & Sendable, Value>(
        isolation: isolated (any Actor)? = #isolation,
        invalidID: RequestID,
        cancel: @escaping @Sendable (RequestID) -> Void,
        start: (_ resume: @escaping @Sendable (sending Value?) -> Void) -> RequestID
    ) async -> Value? {
        let state = State<RequestID, Value>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard state.register(continuation) else {
                    continuation.resume(returning: nil)
                    return
                }
                let id = start { value in
                    state.takeContinuationForCompletion()?.resume(returning: value)
                }
                if let idToCancel = state.recordRequestID(id, invalidID: invalidID) {
                    cancel(idToCancel)
                }
            }
        } onCancel: {
            let (cont, idToCancel) = state.cancel()
            if let idToCancel {
                cancel(idToCancel)
            }
            cont?.resume(returning: nil)
        }
    }

    static func image<Value>(
        isolation: isolated (any Actor)? = #isolation,
        start: (_ resume: @escaping @Sendable (sending Value?) -> Void) -> PHImageRequestID
    ) async -> Value? {
        await perform(
            isolation: isolation,
            invalidID: PHInvalidImageRequestID,
            cancel: { PHImageManager.default().cancelImageRequest($0) },
            start: start
        )
    }

    static func resourceData<Value>(
        isolation: isolated (any Actor)? = #isolation,
        start: (_ resume: @escaping @Sendable (sending Value?) -> Void) -> PHAssetResourceDataRequestID
    ) async -> Value? {
        await perform(
            isolation: isolation,
            invalidID: PHInvalidAssetResourceDataRequestID,
            cancel: { PHAssetResourceManager.default().cancelDataRequest($0) },
            start: start
        )
    }
}

@MainActor
struct AssetThumbnailView: View {
    let asset: PHAsset
    @State private var image: UIImage? = nil

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Color(.secondarySystemBackground)
            }
        }
        .task(id: asset.localIdentifier) {
            let loaded = await loadThumbnail()
            if !Task.isCancelled {
                image = loaded
            }
        }
    }

    private func loadThumbnail() async -> UIImage? {
        await PhotoKitRequest.image { resume in
            let options = PHImageRequestOptions()
            options.deliveryMode = .fastFormat
            options.isNetworkAccessAllowed = false
            return PHImageManager.default().requestImage(
                for: asset,
                targetSize: CGSize(width: 200, height: 200),
                contentMode: .aspectFill,
                options: options
            ) { image, _ in
                resume(image)
            }
        }
    }
}
