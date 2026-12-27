import CryptoKit
import Foundation
import Photos
import UIKit
import UniformTypeIdentifiers

// MARK: - Sendable Wrappers

nonisolated final class AssetBox: @unchecked Sendable {
    let asset: PHAsset

    init(_ asset: PHAsset) {
        self.asset = asset
    }
}

nonisolated enum PhotoHashError: LocalizedError, Sendable {
    case emptyResource
    case missingOriginalResource(String)
    case fileWriteFailed(String)

    var errorDescription: String? {
        switch self {
        case .emptyResource:
            return "리소스 크기가 0바이트입니다 (읽기 실패/보류)"
        case .missingOriginalResource(let label):
            return "원본 리소스(\(label))를 찾을 수 없습니다."
        case .fileWriteFailed(let detail):
            return "임시 업로드 파일 쓰기 실패: \(detail)"
        }
    }
}

private nonisolated final class StreamFileWriteState: @unchecked Sendable {
    private let lock = NSLock()
    private let fileHandle: FileHandle
    private var sha1 = Insecure.SHA1()
    private var byteCount: Int64 = 0
    private var writeError: Error?
    private var requestID: PHAssetResourceDataRequestID = PHInvalidAssetResourceDataRequestID
    private var isCancelled = false
    private var continuation: CheckedContinuation<(sha1Hex: String, byteCount: Int64), Error>?
    private var pendingCompletion: Result<(sha1Hex: String, byteCount: Int64), Error>?
    private var hasResumed = false

    init(fileHandle: FileHandle) {
        self.fileHandle = fileHandle
    }

    func append(_ data: Data) -> PHAssetResourceDataRequestID? {
        lock.lock()
        guard !isCancelled && !hasResumed && writeError == nil else {
            lock.unlock()
            return nil
        }
        do {
            try fileHandle.write(contentsOf: data)
            sha1.update(data: data)
            byteCount += Int64(data.count)
            lock.unlock()
            return nil
        } catch {
            writeError = PhotoHashError.fileWriteFailed(error.localizedDescription)
            let activeID = (requestID != PHInvalidAssetResourceDataRequestID) ? requestID : nil
            lock.unlock()
            return activeID
        }
    }

    func installContinuation(_ continuation: CheckedContinuation<(sha1Hex: String, byteCount: Int64), Error>) -> Bool {
        lock.lock()
        if let pendingCompletion, !hasResumed {
            hasResumed = true
            lock.unlock()
            continuation.resume(with: pendingCompletion)
            return false
        }
        if isCancelled, !hasResumed {
            hasResumed = true
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return false
        }
        self.continuation = continuation
        lock.unlock()
        return true
    }

    func setRequestID(_ id: PHAssetResourceDataRequestID) -> Bool {
        lock.lock()
        requestID = id
        let shouldCancelNow = !hasResumed && (isCancelled || writeError != nil)
        lock.unlock()
        return shouldCancelNow
    }

    func cancel() -> PHAssetResourceDataRequestID? {
        lock.lock()
        isCancelled = true
        let activeID = (requestID != PHInvalidAssetResourceDataRequestID) ? requestID : nil
        let cont = (!hasResumed) ? continuation : nil
        if cont != nil {
            hasResumed = true
            continuation = nil
        } else {
            pendingCompletion = .failure(CancellationError())
        }
        lock.unlock()

        cont?.resume(throwing: CancellationError())
        return activeID
    }

    func complete(with error: Error?) {
        lock.lock()
        if hasResumed {
            lock.unlock()
            return
        }

        let result: Result<(sha1Hex: String, byteCount: Int64), Error>
        if isCancelled {
            result = .failure(CancellationError())
        } else if let writeError {
            result = .failure(writeError)
        } else if let error {
            result = .failure(error)
        } else if byteCount == 0 {
            result = .failure(PhotoHashError.emptyResource)
        } else {
            let digest = sha1.finalize()
            let hex = VerificationUtils.hexString(from: Data(digest))
            result = .success((sha1Hex: hex, byteCount: byteCount))
        }

        if let cont = continuation {
            hasResumed = true
            continuation = nil
            lock.unlock()
            cont.resume(with: result)
        } else {
            pendingCompletion = result
            lock.unlock()
        }
    }
}

private nonisolated final class StreamHashState: @unchecked Sendable {
    private let lock = NSLock()
    private var sha1 = Insecure.SHA1()
    private var byteCount: Int64 = 0
    private var requestID: PHAssetResourceDataRequestID = PHInvalidAssetResourceDataRequestID
    private var isCancelled = false
    private var continuation: CheckedContinuation<(sha1Hex: String, byteCount: Int64), Error>?
    private var pendingCompletion: Result<(sha1Hex: String, byteCount: Int64), Error>?
    private var hasResumed = false

    func append(_ data: Data) {
        lock.lock()
        guard !isCancelled && !hasResumed else {
            lock.unlock()
            return
        }
        sha1.update(data: data)
        byteCount += Int64(data.count)
        lock.unlock()
    }

    func installContinuation(
        _ continuation: CheckedContinuation<(sha1Hex: String, byteCount: Int64), Error>
    ) -> Bool {
        lock.lock()
        if let pendingCompletion, !hasResumed {
            hasResumed = true
            lock.unlock()
            continuation.resume(with: pendingCompletion)
            return false
        }
        if isCancelled, !hasResumed {
            hasResumed = true
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return false
        }
        self.continuation = continuation
        lock.unlock()
        return true
    }

    func setRequestID(_ id: PHAssetResourceDataRequestID) -> Bool {
        lock.lock()
        requestID = id
        let shouldCancelNow = isCancelled
        lock.unlock()
        return shouldCancelNow
    }

    func cancel() -> PHAssetResourceDataRequestID? {
        lock.lock()
        isCancelled = true
        let activeID = (requestID != PHInvalidAssetResourceDataRequestID) ? requestID : nil
        let cont = (!hasResumed) ? continuation : nil
        if cont != nil {
            hasResumed = true
            continuation = nil
        } else {
            pendingCompletion = .failure(CancellationError())
        }
        lock.unlock()

        cont?.resume(throwing: CancellationError())
        return activeID
    }

    func complete(with error: Error?) {
        lock.lock()
        if hasResumed {
            lock.unlock()
            return
        }

        let result: Result<(sha1Hex: String, byteCount: Int64), Error>
        if isCancelled {
            result = .failure(CancellationError())
        } else if let error {
            result = .failure(error)
        } else if byteCount == 0 {
            result = .failure(PhotoHashError.emptyResource)
        } else {
            let digest = sha1.finalize()
            let hex = VerificationUtils.hexString(from: Data(digest))
            result = .success((sha1Hex: hex, byteCount: byteCount))
        }

        if let cont = continuation {
            hasResumed = true
            continuation = nil
            lock.unlock()
            cont.resume(with: result)
        } else {
            pendingCompletion = result
            lock.unlock()
        }
    }
}

private nonisolated final class UIImageBox: @unchecked Sendable {
    let image: UIImage

    init(_ image: UIImage) {
        self.image = image
    }
}

private nonisolated final class LocalImageWaitState: @unchecked Sendable {
    private let lock = NSLock()
    private var requestID: PHImageRequestID = PHInvalidImageRequestID
    private var continuation: CheckedContinuation<UIImageBox?, Never>?
    private var pendingImage: UIImageBox??
    private var hasResumed = false
    private var isCancelled = false

    func install(_ continuation: CheckedContinuation<UIImageBox?, Never>) -> Bool {
        lock.lock()
        if let pendingImage, !hasResumed {
            hasResumed = true
            lock.unlock()
            continuation.resume(returning: pendingImage)
            return false
        }
        if isCancelled, !hasResumed {
            hasResumed = true
            lock.unlock()
            continuation.resume(returning: nil)
            return false
        }
        self.continuation = continuation
        lock.unlock()
        return true
    }

    func setRequestID(_ id: PHImageRequestID) -> Bool {
        lock.lock()
        requestID = id
        let shouldCancelNow = isCancelled
        lock.unlock()
        return shouldCancelNow
    }

    func cancel() -> PHImageRequestID? {
        lock.lock()
        isCancelled = true
        let activeID = (requestID != PHInvalidImageRequestID) ? requestID : nil
        let cont = (!hasResumed) ? continuation : nil
        if cont != nil {
            hasResumed = true
            continuation = nil
        } else {
            pendingImage = .some(nil)
        }
        lock.unlock()
        cont?.resume(returning: nil)
        return activeID
    }

    func finish(with image: UIImage?) {
        let box = image.map { UIImageBox($0) }
        lock.lock()
        guard !hasResumed else {
            lock.unlock()
            return
        }
        if let cont = continuation {
            hasResumed = true
            continuation = nil
            lock.unlock()
            cont.resume(returning: box)
        } else {
            pendingImage = .some(box)
            lock.unlock()
        }
    }
}

// MARK: - Streaming SHA-1 & cloud-prism Verification Logic

nonisolated enum PhotoHasher {
    private static let maxVisualCandidates = 8

    static func streamSHA1(for resource: PHAssetResource) async throws -> (sha1Hex: String, byteCount: Int64) {
        try Task.checkCancellation()

        let state = StreamHashState()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard state.installContinuation(continuation) else {
                    return
                }

                let options = PHAssetResourceRequestOptions()
                options.isNetworkAccessAllowed = true

                let requestID = PHAssetResourceManager.default().requestData(
                    for: resource,
                    options: options,
                    dataReceivedHandler: { chunk in
                        state.append(chunk)
                    },
                    completionHandler: { error in
                        state.complete(with: error)
                    }
                )

                if state.setRequestID(requestID), requestID != PHInvalidAssetResourceDataRequestID {
                    PHAssetResourceManager.default().cancelDataRequest(requestID)
                }
            }
        } onCancel: {
            if let activeID = state.cancel() {
                PHAssetResourceManager.default().cancelDataRequest(activeID)
            }
        }
    }

    private static func fetchLocalImageSignature(for asset: PHAsset) async -> ImageSignature? {
        let state = LocalImageWaitState()
        let imageBox = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard state.install(continuation) else {
                    return
                }

                let options = PHImageRequestOptions()
                options.deliveryMode = .highQualityFormat
                options.resizeMode = .exact
                options.isNetworkAccessAllowed = true

                let reqID = PHImageManager.default().requestImage(
                    for: asset,
                    targetSize: CGSize(width: 512, height: 512),
                    contentMode: .aspectFit,
                    options: options
                ) { image, info in
                    let isDegraded = (info?[PHImageResultIsDegradedKey] as? Bool) == true
                    let isCancelled = (info?[PHImageCancelledKey] as? Bool) == true
                    let hasError = (info?[PHImageErrorKey] != nil)
                    if isDegraded && !isCancelled && !hasError { return }
                    state.finish(with: image)
                }

                if state.setRequestID(reqID), reqID != PHInvalidImageRequestID {
                    PHImageManager.default().cancelImageRequest(reqID)
                }
            }
        } onCancel: {
            if let activeID = state.cancel() {
                PHImageManager.default().cancelImageRequest(activeID)
            }
        }
        guard !Task.isCancelled, let imageBox else { return nil }
        // Decode off PHImageManager's callback thread (which defaults to the main thread).
        return VisualVerifier.decodeImageSignature(from: imageBox.image)
    }

    private static func estimatedFileSize(for resource: PHAssetResource?) -> Int64 {
        guard let resource, resource.responds(to: NSSelectorFromString("fileSize")) else {
            return 0
        }
        return (resource.value(forKey: "fileSize") as? NSNumber)?.int64Value ?? 0
    }

    private static func resolveLivePhotoPairedVideo(
        candidates: [ImmichAssetSummary],
        pairedVideoSHA1: String?,
        editedPairedVideoResource: PHAssetResource?,
        cachedEditedPairedSHA1: inout String?,
        index: ImmichActiveIndex,
        client: ImmichClient
    ) async throws -> (matchedCandidate: ImmichAssetSummary, videoID: String, viaText: String)? {
        let videoType = ImmichMediaType.video.rawValue
        guard let firstCandidate = candidates.first else { return nil }

        // (1) Linked livePhotoVideoId in active/online index
        for candidate in candidates {
            if let linkedID = candidate.livePhotoVideoId,
               let linkedVideo = index.byId[linkedID],
               linkedVideo.type == videoType {
                return (candidate, linkedVideo.id, "ID 교차검증")
            }
        }

        // (2) Original .pairedVideo SHA-1 in active/online videos
        if let pairedHex = pairedVideoSHA1,
           let videoBySHA = index.byChecksumHex[pairedHex]?.first(where: { $0.type == videoType }) {
            return (firstCandidate, videoBySHA.id, "영상 SHA-1 일치")
        }

        // (3) Rendered/edited .fullSizePairedVideo SHA-1 (lazy hash only when 1 & 2 miss)
        if let editedPairedVideoResource {
            if cachedEditedPairedSHA1 == nil {
                do {
                    let hash = try await streamSHA1(for: editedPairedVideoResource)
                    cachedEditedPairedSHA1 = hash.sha1Hex
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    cachedEditedPairedSHA1 = ""
                }
            }
            if let editedHex = cachedEditedPairedSHA1,
               !editedHex.isEmpty,
               let videoByEditedSHA = index.byChecksumHex[editedHex]?.first(where: { $0.type == videoType }) {
                return (firstCandidate, videoByEditedSHA.id, "최종 연결 영상 SHA-1 일치")
            }
        }

        // (4) Single-asset Fail-Closed lookup fallback when visibility="hidden" was skipped or missing from index
        var checkedIDs = Set<String>()
        for candidate in candidates {
            guard let rawLinkedID = candidate.livePhotoVideoId else { continue }
            let linkedID = rawLinkedID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !linkedID.isEmpty,
                  index.byId[linkedID] == nil,
                  checkedIDs.insert(linkedID).inserted else {
                continue
            }
            try Task.checkCancellation()
            if let linkedVideo = try await client.fetchActiveOnlineVideoSummary(assetId: linkedID) {
                return (candidate, linkedVideo.id, "ID 단건 교차검증")
            }
        }

        return nil
    }

    static func verifyAsset(
        _ assetBox: AssetBox,
        against index: ImmichActiveIndex,
        client: ImmichClient
    ) async throws -> VerifiedAssetResult {
        try Task.checkCancellation()

        let asset = assetBox.asset
        let localID = asset.localIdentifier
        let resources = PHAssetResource.assetResources(for: asset)

        let mediaKind: LocalMediaKind
        if asset.mediaType == .video {
            mediaKind = .video
        } else if asset.mediaType == .image && asset.mediaSubtypes.contains(.photoLive) {
            mediaKind = .livePhoto
        } else {
            mediaKind = .photo
        }

        let originalResource: PHAssetResource?
        let editedResource: PHAssetResource?
        let pairedVideoResource: PHAssetResource?
        let editedPairedVideoResource: PHAssetResource?

        if mediaKind == .video {
            originalResource = resources.first { $0.type == .video }
            editedResource = resources.first { $0.type == .fullSizeVideo }
            pairedVideoResource = nil
            editedPairedVideoResource = nil
        } else {
            originalResource = resources.first { $0.type == .photo }
            editedResource = resources.first { $0.type == .fullSizePhoto }
            pairedVideoResource = (mediaKind == .livePhoto)
                ? resources.first { $0.type == .pairedVideo }
                : nil
            editedPairedVideoResource = (mediaKind == .livePhoto)
                ? resources.first { $0.type == .fullSizePairedVideo }
                : nil
        }

        let filename = originalResource?.originalFilename
            ?? resources.first?.originalFilename
            ?? localID
        let hasEditedVersion = resources.contains { resource in
            switch resource.type {
            case .fullSizePhoto, .fullSizeVideo, .fullSizePairedVideo, .adjustmentData:
                return true
            default:
                return false
            }
        }

        guard let originalResource else {
            return VerifiedAssetResult(
                id: localID,
                localIdentifier: localID,
                filename: filename,
                creationDate: asset.creationDate,
                mediaKind: mediaKind,
                pixelWidth: asset.pixelWidth,
                pixelHeight: asset.pixelHeight,
                byteSize: 0,
                primarySHA1: nil,
                pairedVideoSHA1: nil,
                editedSHA1: nil,
                hasEditedVersion: hasEditedVersion,
                category: .readError,
                livePhotoVideoMissing: false,
                reason: "원본 리소스(\(mediaKind == .video ? ".video" : ".photo"))를 찾을 수 없습니다.",
                matchedImmichAsset: nil,
                matchedLivePhotoVideoId: nil,
                errorMessage: "원본 리소스 없음"
            )
        }

        // 1) Stream original resource SHA-1
        let originalHash: (sha1Hex: String, byteCount: Int64)
        do {
            originalHash = try await streamSHA1(for: originalResource)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return VerifiedAssetResult(
                id: localID,
                localIdentifier: localID,
                filename: filename,
                creationDate: asset.creationDate,
                mediaKind: mediaKind,
                pixelWidth: asset.pixelWidth,
                pixelHeight: asset.pixelHeight,
                byteSize: Self.estimatedFileSize(for: originalResource),
                primarySHA1: nil,
                pairedVideoSHA1: nil,
                editedSHA1: nil,
                hasEditedVersion: hasEditedVersion,
                category: .readError,
                livePhotoVideoMissing: false,
                reason: "원본 읽기/다운로드 실패 (Fail-Closed 보류)",
                matchedImmichAsset: nil,
                matchedLivePhotoVideoId: nil,
                errorMessage: error.localizedDescription
            )
        }

        // 2) Live Photo paired video SHA-1 (if .pairedVideo is missing locally, proceed so livePhotoVideoId / .fullSizePairedVideo can still verify)
        var pairedVideoSHA1: String?
        var cachedEditedPairedSHA1: String?
        var totalByteSize = originalHash.byteCount
        if mediaKind == .livePhoto, let pairedVideoResource {
            do {
                let pairedHash = try await streamSHA1(for: pairedVideoResource)
                pairedVideoSHA1 = pairedHash.sha1Hex
                totalByteSize += pairedHash.byteCount
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return VerifiedAssetResult(
                    id: localID,
                    localIdentifier: localID,
                    filename: filename,
                    creationDate: asset.creationDate,
                    mediaKind: mediaKind,
                    pixelWidth: asset.pixelWidth,
                    pixelHeight: asset.pixelHeight,
                    byteSize: totalByteSize,
                    primarySHA1: originalHash.sha1Hex,
                    pairedVideoSHA1: nil,
                    editedSHA1: nil,
                    hasEditedVersion: hasEditedVersion,
                    category: .readError,
                    livePhotoVideoMissing: false,
                    reason: "라이브포토 연결 영상 읽기 실패 (Fail-Closed 보류)",
                    matchedImmichAsset: nil,
                    matchedLivePhotoVideoId: nil,
                    errorMessage: error.localizedDescription
                )
            }
        }

        let expectedType = (mediaKind == .video)
            ? ImmichMediaType.video.rawValue
            : ImmichMediaType.image.rawValue

        // Pass 1A: Original resource SHA-1 exact match
        let exactCandidates = (index.byChecksumHex[originalHash.sha1Hex] ?? [])
            .filter { $0.type == expectedType }

        if !exactCandidates.isEmpty {
            if mediaKind != .livePhoto {
                return VerifiedAssetResult(
                    id: localID,
                    localIdentifier: localID,
                    filename: filename,
                    creationDate: asset.creationDate,
                    mediaKind: mediaKind,
                    pixelWidth: asset.pixelWidth,
                    pixelHeight: asset.pixelHeight,
                    byteSize: totalByteSize,
                    primarySHA1: originalHash.sha1Hex,
                    pairedVideoSHA1: nil,
                    editedSHA1: nil,
                    hasEditedVersion: hasEditedVersion,
                    category: .exactMatch,
                    livePhotoVideoMissing: false,
                    reason: "원본 SHA-1 완전 일치",
                    matchedImmichAsset: exactCandidates.first,
                    matchedLivePhotoVideoId: nil,
                    errorMessage: nil,
                    matchedViaRenderedVersion: false
                )
            }

            if let verified = try await resolveLivePhotoPairedVideo(
                candidates: exactCandidates,
                pairedVideoSHA1: pairedVideoSHA1,
                editedPairedVideoResource: editedPairedVideoResource,
                cachedEditedPairedSHA1: &cachedEditedPairedSHA1,
                index: index,
                client: client
            ) {
                return VerifiedAssetResult(
                    id: localID,
                    localIdentifier: localID,
                    filename: filename,
                    creationDate: asset.creationDate,
                    mediaKind: mediaKind,
                    pixelWidth: asset.pixelWidth,
                    pixelHeight: asset.pixelHeight,
                    byteSize: totalByteSize,
                    primarySHA1: originalHash.sha1Hex,
                    pairedVideoSHA1: pairedVideoSHA1,
                    editedSHA1: nil,
                    hasEditedVersion: hasEditedVersion,
                    category: .exactMatch,
                    livePhotoVideoMissing: false,
                    reason: "라이브포토 원본 사진 + 연결 영상(\(verified.viaText)) 완전 일치",
                    matchedImmichAsset: verified.matchedCandidate,
                    matchedLivePhotoVideoId: verified.videoID,
                    errorMessage: nil,
                    matchedViaRenderedVersion: false
                )
            }

            return VerifiedAssetResult(
                id: localID,
                localIdentifier: localID,
                filename: filename,
                creationDate: asset.creationDate,
                mediaKind: mediaKind,
                pixelWidth: asset.pixelWidth,
                pixelHeight: asset.pixelHeight,
                byteSize: totalByteSize,
                primarySHA1: originalHash.sha1Hex,
                pairedVideoSHA1: pairedVideoSHA1,
                editedSHA1: nil,
                hasEditedVersion: hasEditedVersion,
                category: .missingOrIncomplete,
                livePhotoVideoMissing: true,
                reason: "정지 사진은 일치하나 라이브포토 연결 영상이 Immich 활성·온라인 목록에 없음 (livePhotoVideoMissing)",
                matchedImmichAsset: exactCandidates.first,
                matchedLivePhotoVideoId: nil,
                errorMessage: nil,
                matchedViaRenderedVersion: false
            )
        }

        // Pass 1B: Rendered/current resource (.fullSizePhoto / .fullSizeVideo) SHA-1 exact match.
        // Immich iOS app uploads the rendered version (e.g., Photographic Styles / Portrait / edits),
        // so an exact byte-for-byte SHA-1 match on .fullSizePhoto/.fullSizeVideo IS cryptographically verified.
        var editedSHA1: String?
        var editedByteSize: Int64?
        if let editedResource {
            do {
                let editedHash = try await streamSHA1(for: editedResource)
                editedSHA1 = editedHash.sha1Hex
                editedByteSize = editedHash.byteCount
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                editedSHA1 = nil
                editedByteSize = nil
            }
        }

        if let editedHex = editedSHA1 {
            let renderedCandidates = (index.byChecksumHex[editedHex] ?? [])
                .filter { $0.type == expectedType }
            if !renderedCandidates.isEmpty {
                let resourceLabel = (mediaKind == .video) ? ".fullSizeVideo" : ".fullSizePhoto"
                if mediaKind != .livePhoto {
                    return VerifiedAssetResult(
                        id: localID,
                        localIdentifier: localID,
                        filename: filename,
                        creationDate: asset.creationDate,
                        mediaKind: mediaKind,
                        pixelWidth: asset.pixelWidth,
                        pixelHeight: asset.pixelHeight,
                        byteSize: totalByteSize,
                        primarySHA1: originalHash.sha1Hex,
                        pairedVideoSHA1: nil,
                        editedSHA1: editedHex,
                        hasEditedVersion: hasEditedVersion,
                        category: .exactMatch,
                        livePhotoVideoMissing: false,
                        reason: "최종 렌더링/편집본(\(resourceLabel)) SHA-1 완전 일치",
                        matchedImmichAsset: renderedCandidates.first,
                        matchedLivePhotoVideoId: nil,
                        errorMessage: nil,
                        matchedViaRenderedVersion: true
                    )
                }

                if let verified = try await resolveLivePhotoPairedVideo(
                    candidates: renderedCandidates,
                    pairedVideoSHA1: pairedVideoSHA1,
                    editedPairedVideoResource: editedPairedVideoResource,
                    cachedEditedPairedSHA1: &cachedEditedPairedSHA1,
                    index: index,
                    client: client
                ) {
                    return VerifiedAssetResult(
                        id: localID,
                        localIdentifier: localID,
                        filename: filename,
                        creationDate: asset.creationDate,
                        mediaKind: mediaKind,
                        pixelWidth: asset.pixelWidth,
                        pixelHeight: asset.pixelHeight,
                        byteSize: totalByteSize,
                        primarySHA1: originalHash.sha1Hex,
                        pairedVideoSHA1: pairedVideoSHA1,
                        editedSHA1: editedHex,
                        hasEditedVersion: hasEditedVersion,
                        category: .exactMatch,
                        livePhotoVideoMissing: false,
                        reason: "라이브포토 최종 렌더링본(\(resourceLabel)) + 연결 영상(\(verified.viaText)) 완전 일치",
                        matchedImmichAsset: verified.matchedCandidate,
                        matchedLivePhotoVideoId: verified.videoID,
                        errorMessage: nil,
                        matchedViaRenderedVersion: true
                    )
                }

                return VerifiedAssetResult(
                    id: localID,
                    localIdentifier: localID,
                    filename: filename,
                    creationDate: asset.creationDate,
                    mediaKind: mediaKind,
                    pixelWidth: asset.pixelWidth,
                    pixelHeight: asset.pixelHeight,
                    byteSize: totalByteSize,
                    primarySHA1: originalHash.sha1Hex,
                    pairedVideoSHA1: pairedVideoSHA1,
                    editedSHA1: editedHex,
                    hasEditedVersion: hasEditedVersion,
                    category: .missingOrIncomplete,
                    livePhotoVideoMissing: true,
                    reason: "최종 정지 사진은 일치하나 라이브포토 연결 영상이 Immich 활성·온라인 목록에 없음 (livePhotoVideoMissing)",
                    matchedImmichAsset: renderedCandidates.first,
                    matchedLivePhotoVideoId: nil,
                    errorMessage: nil,
                    matchedViaRenderedVersion: true
                )
            }
        }

        // Pass 2: cloud-prism multi-signal candidate gathering + visual & quality/burst verification
        let localDate = asset.creationDate
        let localStem = VerificationUtils.normalizeFilenameStem(filename)
        var candidateList: [ImmichAssetSummary] = []
        var seenCandidateIDs = Set<String>()

        // Pass 2 candidate gathering (3 priority tiers to prevent IMG_xxxx rollovers from starving exact-time hits):
        //   1. Same filename stem AND |dt| <= 24h (sorted closest-in-time first)
        //   2. Capture timestamp buckets (±5s, plus ±local timezone offset fallback)
        //   3. Distant same unique filename stem hits (if slots remain)
        var distantUniqueStemHits: [ImmichAssetSummary] = []
        if localStem.count >= 4, let stemHits = index.byStem[localStem] {
            let isUniqueStem = localStem.count >= 16 || VisualVerifier.isUniqueAssetStem(localStem)
            var closeStemHits: [ImmichAssetSummary] = []

            for item in stemHits where item.type == expectedType {
                let timeClose: Bool
                if let ld = localDate, let cd = item.captureDate {
                    timeClose = abs(cd.timeIntervalSince(ld)) <= 86_400
                } else {
                    timeClose = false
                }
                if timeClose {
                    closeStemHits.append(item)
                } else if isUniqueStem {
                    distantUniqueStemHits.append(item)
                }
            }

            if let ld = localDate {
                closeStemHits.sort { a, b in
                    let da = a.captureDate.map { abs($0.timeIntervalSince(ld)) } ?? .greatestFiniteMagnitude
                    let db = b.captureDate.map { abs($0.timeIntervalSince(ld)) } ?? .greatestFiniteMagnitude
                    return da < db
                }
                distantUniqueStemHits.sort { a, b in
                    let da = a.captureDate.map { abs($0.timeIntervalSince(ld)) } ?? .greatestFiniteMagnitude
                    let db = b.captureDate.map { abs($0.timeIntervalSince(ld)) } ?? .greatestFiniteMagnitude
                    return da < db
                }
            }

            for item in closeStemHits {
                if candidateList.count >= maxVisualCandidates { break }
                if seenCandidateIDs.insert(item.id).inserted {
                    candidateList.append(item)
                }
            }
        }

        // Tier 2: Capture timestamp bucket candidates (±5s, plus ±local timezone offset fallback for EXIF-naive timestamps)
        if candidateList.count < maxVisualCandidates, let localDate {
            var targetDates: [Date] = [localDate]
            let tzOffset = TimeInterval(TimeZone.current.secondsFromGMT(for: localDate))
            if tzOffset != 0 {
                targetDates.append(localDate.addingTimeInterval(tzOffset))
                targetDates.append(localDate.addingTimeInterval(-tzOffset))
            }

            for targetDate in targetDates {
                if candidateList.count >= maxVisualCandidates { break }
                let centerBucket = VerificationUtils.captureBucket(for: targetDate)
                for bucket in (centerBucket - 1)...(centerBucket + 1) {
                    for item in (index.byCaptureBucket[bucket] ?? []) where item.type == expectedType {
                        if candidateList.count >= maxVisualCandidates { break }
                        guard let cd = item.captureDate, abs(cd.timeIntervalSince(targetDate)) <= 5.0 else {
                            continue
                        }
                        if seenCandidateIDs.insert(item.id).inserted {
                            candidateList.append(item)
                        }
                    }
                }
            }
        }

        // Tier 3: Distant unique-stem hits only fill remaining slots.
        if candidateList.count < maxVisualCandidates && !distantUniqueStemHits.isEmpty {
            for item in distantUniqueStemHits {
                if candidateList.count >= maxVisualCandidates { break }
                if seenCandidateIDs.insert(item.id).inserted {
                    candidateList.append(item)
                }
            }
        }

        if !candidateList.isEmpty {
            let localW = asset.pixelWidth
            let localH = asset.pixelHeight
            let localDuration: Double? = (mediaKind == .video && asset.duration > 0) ? asset.duration : nil
            let effectiveVideoLocalSize: Int64 = {
                if let editedByteSize, editedByteSize > 0 {
                    return editedByteSize
                }
                return totalByteSize
            }()

            let localSig = await fetchLocalImageSignature(for: asset)
            try Task.checkCancellation()
            var evaluatedAnyVisual = false
            var rejectedVideoVisuals: [String: VisualSimilarity] = [:]

            struct VisualEval: Sendable {
                let candidate: ImmichAssetSummary
                let similarity: VisualSimilarity
                let basePass: Bool
                let guardWarnings: [String]
                let stemMatched: Bool
                let timeDelta: TimeInterval?
                let hasActiveLinkedVideo: Bool
            }

            var passingVisuals: [VisualEval] = []

            if let localSig {
                for candidate in candidateList {
                    try Task.checkCancellation()
                    guard let candSig = await client.fetchThumbnailSignature(assetId: candidate.id) else {
                        continue
                    }
                    evaluatedAnyVisual = true
                    let sim = VisualVerifier.compareSignatures(candSig, localSig)

                    let reviewBand = sim.lowVarianceWarning
                        || sim.dhashDistance <= VisualVerifier.reviewMaxDHashDistance
                        || sim.rgbCorrelation >= VisualVerifier.reviewMinRGBCorrelation
                    guard reviewBand else {
                        if mediaKind == .video {
                            rejectedVideoVisuals[candidate.id] = sim
                        }
                        // Visually distinct photo/video (e.g., burst neighbor within ±2s) -> reject!
                        continue
                    }

                    let stemMatched = !localStem.isEmpty && candidate.normalizedStem == localStem
                    let timeDelta: TimeInterval? = {
                        guard let ld = localDate, let cd = candidate.captureDate else { return nil }
                        return abs(cd.timeIntervalSince(ld))
                    }()
                    let hasActiveLinkedVideo: Bool = {
                        guard let linkedID = candidate.livePhotoVideoId,
                              let video = index.byId[linkedID] else {
                            return false
                        }
                        return video.type == ImmichMediaType.video.rawValue
                    }()

                    var warnings: [String] = []
                    if sim.lowVarianceWarning {
                        warnings.append("단색/저대비 이미지로 수동 확인 필요")
                    }

                    let basePass: Bool
                    if mediaKind == .video {
                        basePass = !sim.lowVarianceWarning
                            && sim.dhashDistance <= VisualVerifier.videoSafeMaxDHashDistance
                            && sim.rgbCorrelation >= VisualVerifier.videoSafeMinRGBCorrelation
                            && sim.chromaMAE <= VisualVerifier.videoSafeMaxChromaMAE
                            && sim.aspectRatioDiff <= VisualVerifier.safeMaxAspectRatioDiff
                        warnings.append(
                            contentsOf: VisualVerifier.checkVideoQualityRegression(
                                localW: localW,
                                localH: localH,
                                localDuration: localDuration,
                                localSize: effectiveVideoLocalSize,
                                immichW: candidate.width,
                                immichH: candidate.height,
                                immichDuration: candidate.durationSeconds,
                                immichSize: candidate.fileSizeInBytes
                            )
                        )
                        if !stemMatched && (timeDelta == nil || timeDelta! > 2.0) {
                            warnings.append("파일명 불일치 단일 키프레임 후보")
                        }
                    } else {
                        basePass = !sim.lowVarianceWarning
                            && sim.dhashDistance <= VisualVerifier.safeMaxDHashDistance
                            && sim.rgbCorrelation >= VisualVerifier.safeMinRGBCorrelation
                        warnings.append(
                            contentsOf: VisualVerifier.checkImageQualityRegression(
                                localW: localW,
                                localH: localH,
                                localFilename: filename,
                                immichW: candidate.width,
                                immichH: candidate.height,
                                immichFilename: candidate.originalFileName
                            )
                        )
                        warnings.append(contentsOf: VisualVerifier.collectSecondaryVisualGuardViolations(sim))
                    }

                    if let burst = VisualVerifier.detectBurstMetadataMismatch(
                        localName: filename,
                        localDate: localDate,
                        immichName: candidate.originalFileName,
                        immichDate: candidate.captureDate
                    ) {
                        warnings.append(burst)
                    }

                    passingVisuals.append(
                        VisualEval(
                            candidate: candidate,
                            similarity: sim,
                            basePass: basePass,
                            guardWarnings: warnings,
                            stemMatched: stemMatched,
                            timeDelta: timeDelta,
                            hasActiveLinkedVideo: hasActiveLinkedVideo
                        )
                    )
                }
            }

            try Task.checkCancellation()

            passingVisuals.sort { eval, current in
                let evalSafe = eval.basePass && eval.guardWarnings.isEmpty
                let currSafe = current.basePass && current.guardWarnings.isEmpty
                if evalSafe != currSafe { return evalSafe }
                if mediaKind == .livePhoto && eval.hasActiveLinkedVideo != current.hasActiveLinkedVideo {
                    return eval.hasActiveLinkedVideo
                }
                if abs(eval.similarity.rgbCorrelation - current.similarity.rgbCorrelation) > 1e-4 {
                    return eval.similarity.rgbCorrelation > current.similarity.rgbCorrelation
                }
                if eval.similarity.dhashDistance != current.similarity.dhashDistance {
                    return eval.similarity.dhashDistance < current.similarity.dhashDistance
                }
                if eval.stemMatched != current.stemMatched {
                    return eval.stemMatched
                }
                return (eval.candidate.fileSizeInBytes ?? 0) > (current.candidate.fileSizeInBytes ?? 0)
            }

            func formatReasonParts(for eval: VisualEval) -> [String] {
                var parts: [String] = [
                    String(format: "시각 유사도 %.1f%% · dHash %d/64", eval.similarity.displaySimilarityPercent, eval.similarity.dhashDistance)
                ]
                if let td = eval.timeDelta {
                    if td >= 3600 {
                        parts.append(String(format: "±%.1f시간", td / 3600.0))
                    } else {
                        parts.append(String(format: "±%.1f초", td))
                    }
                }
                if eval.stemMatched {
                    parts.append("동일 파일명")
                }
                return parts
            }

            if let best = passingVisuals.first {
                let visuallySafe = best.basePass && best.guardWarnings.isEmpty
                let reasonParts = formatReasonParts(for: best)

                if mediaKind == .livePhoto {
                    if let verified = try await resolveLivePhotoPairedVideo(
                        candidates: passingVisuals.map(\.candidate),
                        pairedVideoSHA1: pairedVideoSHA1,
                        editedPairedVideoResource: editedPairedVideoResource,
                        cachedEditedPairedSHA1: &cachedEditedPairedSHA1,
                        index: index,
                        client: client
                    ) {
                        let chosen = passingVisuals.first(where: { $0.candidate.id == verified.matchedCandidate.id }) ?? best
                        let chosenSafe = chosen.basePass && chosen.guardWarnings.isEmpty
                        let chosenReasonParts = formatReasonParts(for: chosen)
                        return VerifiedAssetResult(
                            id: localID,
                            localIdentifier: localID,
                            filename: filename,
                            creationDate: localDate,
                            mediaKind: mediaKind,
                            pixelWidth: localW,
                            pixelHeight: localH,
                            byteSize: totalByteSize,
                            primarySHA1: originalHash.sha1Hex,
                            pairedVideoSHA1: pairedVideoSHA1,
                            editedSHA1: editedSHA1,
                            hasEditedVersion: hasEditedVersion,
                            category: .metadataMatch,
                            livePhotoVideoMissing: false,
                            reason: "\(chosenReasonParts.joined(separator: " · ")) (연결 영상 확인: \(verified.viaText))",
                            matchedImmichAsset: verified.matchedCandidate,
                            matchedLivePhotoVideoId: verified.videoID,
                            errorMessage: nil,
                            visualSimilarityPercent: chosen.similarity.displaySimilarityPercent,
                            dhashDistance: chosen.similarity.dhashDistance,
                            visualVerifiedSafe: chosenSafe,
                            guardWarnings: chosen.guardWarnings
                        )
                    }

                    return VerifiedAssetResult(
                        id: localID,
                        localIdentifier: localID,
                        filename: filename,
                        creationDate: localDate,
                        mediaKind: mediaKind,
                        pixelWidth: localW,
                        pixelHeight: localH,
                        byteSize: totalByteSize,
                        primarySHA1: originalHash.sha1Hex,
                        pairedVideoSHA1: pairedVideoSHA1,
                        editedSHA1: editedSHA1,
                        hasEditedVersion: hasEditedVersion,
                        category: .missingOrIncomplete,
                        livePhotoVideoMissing: true,
                        reason: "시각 유사(\(reasonParts.joined(separator: " · ")))하나 라이브포토 연결 영상이 Immich 활성 목록에 없음",
                        matchedImmichAsset: best.candidate,
                        matchedLivePhotoVideoId: nil,
                        errorMessage: nil,
                        visualSimilarityPercent: best.similarity.displaySimilarityPercent,
                        dhashDistance: best.similarity.dhashDistance,
                        visualVerifiedSafe: false,
                        guardWarnings: best.guardWarnings
                    )
                }

                return VerifiedAssetResult(
                    id: localID,
                    localIdentifier: localID,
                    filename: filename,
                    creationDate: localDate,
                    mediaKind: mediaKind,
                    pixelWidth: localW,
                    pixelHeight: localH,
                    byteSize: totalByteSize,
                    primarySHA1: originalHash.sha1Hex,
                    pairedVideoSHA1: pairedVideoSHA1,
                    editedSHA1: editedSHA1,
                    hasEditedVersion: hasEditedVersion,
                    category: .metadataMatch,
                    livePhotoVideoMissing: false,
                    reason: reasonParts.joined(separator: " · "),
                    matchedImmichAsset: best.candidate,
                    matchedLivePhotoVideoId: nil,
                    errorMessage: nil,
                    visualSimilarityPercent: best.similarity.displaySimilarityPercent,
                    dhashDistance: best.similarity.dhashDistance,
                    visualVerifiedSafe: visuallySafe,
                    guardWarnings: best.guardWarnings
                )
            }

            // Fail-closed video keyframe-drift fallback:
            // iOS PHImageManager typically returns t=0 while Immich extracts a representative keyframe.
            if mediaKind == .video, evaluatedAnyVisual,
               let ld = localDate,
               let lDur = localDuration, lDur.isFinite, lDur > 0 {
                let driftCandidates = candidateList.compactMap { candidate -> (candidate: ImmichAssetSummary, timeDelta: TimeInterval, absDurDiff: Double, immichDuration: Double)? in
                    guard VisualVerifier.isSameUniqueAssetStemPair(filename, candidate.originalFileName),
                          let cd = candidate.captureDate else {
                        return nil
                    }
                    let timeDelta = abs(cd.timeIntervalSince(ld))
                    guard timeDelta <= 2.0,
                          let iDur = candidate.durationSeconds, iDur.isFinite, iDur > 0 else {
                        return nil
                    }
                    let absDurDiff = abs(lDur - iDur)
                    let relDurDiff = absDurDiff / max(lDur, iDur, 1e-6)
                    guard absDurDiff <= 0.5 || relDurDiff <= 0.01 else {
                        return nil
                    }
                    return (candidate, timeDelta, absDurDiff, iDur)
                }.sorted { a, b in
                    if abs(a.absDurDiff - b.absDurDiff) > 1e-6 {
                        return a.absDurDiff < b.absDurDiff
                    }
                    return (a.candidate.fileSizeInBytes ?? 0) > (b.candidate.fileSizeInBytes ?? 0)
                }

                if let bestDrift = driftCandidates.first {
                    let regressionWarnings = VisualVerifier.checkVideoQualityRegression(
                        localW: localW,
                        localH: localH,
                        localDuration: lDur,
                        localSize: effectiveVideoLocalSize,
                        immichW: bestDrift.candidate.width,
                        immichH: bestDrift.candidate.height,
                        immichDuration: bestDrift.immichDuration,
                        immichSize: bestDrift.candidate.fileSizeInBytes
                    )
                    let rejectedSim = rejectedVideoVisuals[bestDrift.candidate.id]
                    let reason = String(
                        format: "고유 파일명 · ±%.1f초 · 재생시간 일치(%.1f초 ↔ %.1f초) · 키프레임 시점 차이",
                        bestDrift.timeDelta,
                        lDur,
                        bestDrift.immichDuration
                    )
                    return VerifiedAssetResult(
                        id: localID,
                        localIdentifier: localID,
                        filename: filename,
                        creationDate: localDate,
                        mediaKind: mediaKind,
                        pixelWidth: localW,
                        pixelHeight: localH,
                        byteSize: totalByteSize,
                        primarySHA1: originalHash.sha1Hex,
                        pairedVideoSHA1: pairedVideoSHA1,
                        editedSHA1: editedSHA1,
                        hasEditedVersion: hasEditedVersion,
                        category: .metadataMatch,
                        livePhotoVideoMissing: false,
                        reason: reason,
                        matchedImmichAsset: bestDrift.candidate,
                        matchedLivePhotoVideoId: nil,
                        errorMessage: nil,
                        visualSimilarityPercent: rejectedSim?.displaySimilarityPercent,
                        dhashDistance: rejectedSim?.dhashDistance,
                        visualVerifiedSafe: false,
                        guardWarnings: ["키프레임 추출 시점 차이 — 수동 확인 필요"] + regressionWarnings
                    )
                }
            }

            // Fail-closed metadata-only fallback ONLY if visual preview comparison could not run at all.
            if !evaluatedAnyVisual, let localDate {
                let fallback = candidateList.first { candidate in
                    guard let cd = candidate.captureDate, abs(cd.timeIntervalSince(localDate)) <= 2.0 else {
                        return false
                    }
                    let sameStem = VisualVerifier.isSameUniqueAssetStemPair(filename, candidate.originalFileName)
                    if mediaKind == .video, !sameStem,
                       let lDur = localDuration, lDur.isFinite, lDur > 0,
                       let iDur = candidate.durationSeconds, iDur.isFinite, iDur > 0 {
                        let absDiff = abs(lDur - iDur)
                        let relDiff = absDiff / max(lDur, iDur, 1e-6)
                        if absDiff > VisualVerifier.videoMaxDurationAbsDiffSecs && relDiff > VisualVerifier.videoMaxDurationRelDiff {
                            return false
                        }
                    }
                    let sameOrHigherRes: Bool
                    if localW > 0, localH > 0,
                       let cw = candidate.width, let ch = candidate.height, cw > 0, ch > 0 {
                        sameOrHigherRes = max(cw, ch) >= max(localW, localH) && min(cw, ch) >= min(localW, localH)
                    } else {
                        sameOrHigherRes = false
                    }
                    return sameStem || sameOrHigherRes
                }

                if let fallback {
                    var fallbackWarnings = ["시각 프리뷰 비교 불가 — 수동 확인 필요"]
                    if mediaKind == .video {
                        fallbackWarnings.append(
                            contentsOf: VisualVerifier.checkVideoQualityRegression(
                                localW: localW,
                                localH: localH,
                                localDuration: localDuration,
                                localSize: effectiveVideoLocalSize,
                                immichW: fallback.width,
                                immichH: fallback.height,
                                immichDuration: fallback.durationSeconds,
                                immichSize: fallback.fileSizeInBytes
                            )
                        )
                    } else {
                        fallbackWarnings.append(
                            contentsOf: VisualVerifier.checkImageQualityRegression(
                                localW: localW,
                                localH: localH,
                                localFilename: filename,
                                immichW: fallback.width,
                                immichH: fallback.height,
                                immichFilename: fallback.originalFileName
                            )
                        )
                    }
                    if let burst = VisualVerifier.detectBurstMetadataMismatch(
                        localName: filename,
                        localDate: localDate,
                        immichName: fallback.originalFileName,
                        immichDate: fallback.captureDate
                    ) {
                        fallbackWarnings.append(burst)
                    }

                    if mediaKind == .livePhoto {
                        guard let verified = try await resolveLivePhotoPairedVideo(
                            candidates: [fallback],
                            pairedVideoSHA1: pairedVideoSHA1,
                            editedPairedVideoResource: editedPairedVideoResource,
                            cachedEditedPairedSHA1: &cachedEditedPairedSHA1,
                            index: index,
                            client: client
                        ) else {
                            return VerifiedAssetResult(
                                id: localID,
                                localIdentifier: localID,
                                filename: filename,
                                creationDate: localDate,
                                mediaKind: mediaKind,
                                pixelWidth: localW,
                                pixelHeight: localH,
                                byteSize: totalByteSize,
                                primarySHA1: originalHash.sha1Hex,
                                pairedVideoSHA1: pairedVideoSHA1,
                                editedSHA1: editedSHA1,
                                hasEditedVersion: hasEditedVersion,
                                category: .missingOrIncomplete,
                                livePhotoVideoMissing: true,
                                reason: "시각 비교 불가 상태에서 메타데이터만 유사하나 라이브포토 연결 영상이 없음",
                                matchedImmichAsset: fallback,
                                matchedLivePhotoVideoId: nil,
                                errorMessage: nil,
                                visualVerifiedSafe: false,
                                guardWarnings: fallbackWarnings
                            )
                        }
                        return VerifiedAssetResult(
                            id: localID,
                            localIdentifier: localID,
                            filename: filename,
                            creationDate: localDate,
                            mediaKind: mediaKind,
                            pixelWidth: localW,
                            pixelHeight: localH,
                            byteSize: totalByteSize,
                            primarySHA1: originalHash.sha1Hex,
                            pairedVideoSHA1: pairedVideoSHA1,
                            editedSHA1: editedSHA1,
                            hasEditedVersion: hasEditedVersion,
                            category: .metadataMatch,
                            livePhotoVideoMissing: false,
                            reason: "시각 비교 불가 · 메타데이터 일치 후보 (연결 영상 확인: \(verified.viaText))",
                            matchedImmichAsset: verified.matchedCandidate,
                            matchedLivePhotoVideoId: verified.videoID,
                            errorMessage: nil,
                            visualVerifiedSafe: false,
                            guardWarnings: fallbackWarnings
                        )
                    }

                    return VerifiedAssetResult(
                        id: localID,
                        localIdentifier: localID,
                        filename: filename,
                        creationDate: localDate,
                        mediaKind: mediaKind,
                        pixelWidth: localW,
                        pixelHeight: localH,
                        byteSize: totalByteSize,
                        primarySHA1: originalHash.sha1Hex,
                        pairedVideoSHA1: pairedVideoSHA1,
                        editedSHA1: editedSHA1,
                        hasEditedVersion: hasEditedVersion,
                        category: .metadataMatch,
                        livePhotoVideoMissing: false,
                        reason: "시각 비교 불가 · 메타데이터 일치 후보",
                        matchedImmichAsset: fallback,
                        matchedLivePhotoVideoId: nil,
                        errorMessage: nil,
                        visualVerifiedSafe: false,
                        guardWarnings: fallbackWarnings
                    )
                }
            }
        }

        // Pass 3: Not found in Immich active index
        return VerifiedAssetResult(
            id: localID,
            localIdentifier: localID,
            filename: filename,
            creationDate: asset.creationDate,
            mediaKind: mediaKind,
            pixelWidth: asset.pixelWidth,
            pixelHeight: asset.pixelHeight,
            byteSize: totalByteSize,
            primarySHA1: originalHash.sha1Hex,
            pairedVideoSHA1: pairedVideoSHA1,
            editedSHA1: editedSHA1,
            hasEditedVersion: hasEditedVersion,
            category: .missingOrIncomplete,
            livePhotoVideoMissing: false,
            reason: "Immich 활성·온라인 라이브러리에서 일치 항목 없음",
            matchedImmichAsset: nil,
            matchedLivePhotoVideoId: nil,
            errorMessage: nil
        )
    }

    // MARK: - Zero-Reencoding Original Upload (POST /api/assets)

    private static func resolveMIMEType(for resource: PHAssetResource, filename: String) -> String {
        if let uti = UTType(resource.uniformTypeIdentifier),
           let mime = uti.preferredMIMEType,
           !mime.isEmpty {
            return mime
        }
        let ext = URL(fileURLWithPath: filename).pathExtension.lowercased()
        switch ext {
        case "heic", "heif":
            return "image/heic"
        case "jpg", "jpeg":
            return "image/jpeg"
        case "png":
            return "image/png"
        case "gif":
            return "image/gif"
        case "webp":
            return "image/webp"
        case "dng":
            return "image/x-adobe-dng"
        case "mov":
            return "video/quicktime"
        case "mp4", "m4v":
            return "video/mp4"
        default:
            return "application/octet-stream"
        }
    }

    private static func sanitizeMultipartFilename(_ filename: String) -> String {
        let filteredScalars = filename.unicodeScalars.filter { scalar in
            scalar.value >= 0x20 && scalar.value != 0x7F
        }
        let cleaned = String(String.UnicodeScalarView(filteredScalars))
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: "\"", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "upload.bin" : cleaned
    }

    private static func fallbackFilename(
        for resource: PHAssetResource,
        localIdentifier: String,
        defaultExtension: String
    ) -> String {
        if !resource.originalFilename.isEmpty {
            return resource.originalFilename
        }
        let ext = UTType(resource.uniformTypeIdentifier)?.preferredFilenameExtension ?? defaultExtension
        let safeID = localIdentifier.replacingOccurrences(of: "/", with: "_")
        return "\(safeID).\(ext)"
    }

    static func cleanupOrphanedUploadTempFiles() {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory
        guard let entries = try? fm.contentsOfDirectory(
            at: tempDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        for url in entries {
            let name = url.lastPathComponent
            if name.hasPrefix("immich-upload-") && name.hasSuffix(".multipart") {
                try? fm.removeItem(at: url)
            }
        }
    }

    private static func iso8601Timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private static func streamResource(
        _ resource: PHAssetResource,
        into fileHandle: FileHandle
    ) async throws -> (sha1Hex: String, byteCount: Int64) {
        try Task.checkCancellation()
        let state = StreamFileWriteState(fileHandle: fileHandle)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard state.installContinuation(continuation) else {
                    return
                }

                let options = PHAssetResourceRequestOptions()
                options.isNetworkAccessAllowed = true

                let requestID = PHAssetResourceManager.default().requestData(
                    for: resource,
                    options: options,
                    dataReceivedHandler: { chunk in
                        if let cancelID = state.append(chunk) {
                            PHAssetResourceManager.default().cancelDataRequest(cancelID)
                        }
                    },
                    completionHandler: { error in
                        state.complete(with: error)
                    }
                )

                if state.setRequestID(requestID), requestID != PHInvalidAssetResourceDataRequestID {
                    PHAssetResourceManager.default().cancelDataRequest(requestID)
                }
            }
        } onCancel: {
            if let activeID = state.cancel() {
                PHAssetResourceManager.default().cancelDataRequest(activeID)
            }
        }
    }

    static func writeMultipartUploadFile(
        for resource: PHAssetResource,
        filename: String,
        deviceAssetId: String,
        deviceId: String,
        createdAt: Date,
        modifiedAt: Date,
        livePhotoVideoId: String?,
        visibility: String? = nil
    ) async throws -> (fileURL: URL, boundary: String, sha1Hex: String, byteCount: Int64) {
        try Task.checkCancellation()

        let boundary = "ImmichVerifierBoundary-\(UUID().uuidString)"
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("immich-upload-\(UUID().uuidString).multipart")

        guard FileManager.default.createFile(atPath: tempURL.path, contents: nil) else {
            throw PhotoHashError.fileWriteFailed("임시 파일을 생성할 수 없습니다.")
        }

        let fileHandle: FileHandle
        do {
            fileHandle = try FileHandle(forWritingTo: tempURL)
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            throw PhotoHashError.fileWriteFailed(error.localizedDescription)
        }

        var isClosed = false
        var didFinishCleanly = false
        defer {
            if !isClosed {
                try? fileHandle.close()
            }
            if !didFinishCleanly {
                try? FileManager.default.removeItem(at: tempURL)
            }
        }

        var preamble = ""
        func appendField(_ name: String, _ value: String) {
            preamble += "--\(boundary)\r\n"
            preamble += "Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n"
            preamble += "\(value)\r\n"
        }

        appendField("deviceAssetId", deviceAssetId)
        appendField("deviceId", deviceId)
        appendField("fileCreatedAt", iso8601Timestamp(createdAt))
        appendField("fileModifiedAt", iso8601Timestamp(modifiedAt))
        if let livePhotoVideoId, !livePhotoVideoId.isEmpty {
            appendField("livePhotoVideoId", livePhotoVideoId)
        }
        if let visibility, !visibility.isEmpty {
            appendField("visibility", visibility)
        }

        let safeFilename = sanitizeMultipartFilename(filename)
        let mimeType = resolveMIMEType(for: resource, filename: safeFilename)
        preamble += "--\(boundary)\r\n"
        preamble += "Content-Disposition: form-data; name=\"assetData\"; filename=\"\(safeFilename)\"\r\n"
        preamble += "Content-Type: \(mimeType)\r\n\r\n"

        do {
            try fileHandle.write(contentsOf: Data(preamble.utf8))
        } catch {
            throw PhotoHashError.fileWriteFailed(error.localizedDescription)
        }

        let streamResult = try await streamResource(resource, into: fileHandle)

        do {
            try fileHandle.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
        } catch {
            throw PhotoHashError.fileWriteFailed(error.localizedDescription)
        }

        do {
            try fileHandle.close()
            isClosed = true
        } catch {
            throw PhotoHashError.fileWriteFailed(error.localizedDescription)
        }

        didFinishCleanly = true
        return (
            fileURL: tempURL,
            boundary: boundary,
            sha1Hex: streamResult.sha1Hex,
            byteCount: streamResult.byteCount
        )
    }

    static func uploadOriginalAsset(
        _ assetBox: AssetBox,
        primarySHA1: String?,
        to client: ImmichClient
    ) async throws -> ImmichUploadResult {
        try Task.checkCancellation()

        let asset = assetBox.asset
        let resources = PHAssetResource.assetResources(for: asset)
        let createdAt = asset.creationDate ?? Date()
        let modifiedAt = asset.modificationDate ?? createdAt
        let shaTag = String((primarySHA1 ?? UUID().uuidString).prefix(12))
        let deviceId = "ImmichPhotoVerifier-iOS"

        if asset.mediaType == .video {
            guard let videoResource = resources.first(where: { $0.type == .video }) else {
                throw PhotoHashError.missingOriginalResource(".video")
            }
            let filename = fallbackFilename(
                for: videoResource,
                localIdentifier: asset.localIdentifier,
                defaultExtension: "mov"
            )
            let prepared = try await writeMultipartUploadFile(
                for: videoResource,
                filename: filename,
                deviceAssetId: "\(asset.localIdentifier)-orig-\(shaTag)",
                deviceId: deviceId,
                createdAt: createdAt,
                modifiedAt: modifiedAt,
                livePhotoVideoId: nil
            )
            defer { try? FileManager.default.removeItem(at: prepared.fileURL) }
            return try await client.uploadAssetMultipartFile(
                fileURL: prepared.fileURL,
                boundary: prepared.boundary,
                checksumHex: prepared.sha1Hex
            )
        }

        guard let photoResource = resources.first(where: { $0.type == .photo }) else {
            throw PhotoHashError.missingOriginalResource(".photo")
        }

        var videoUpload: ImmichUploadResult?
        if asset.mediaType == .image,
           asset.mediaSubtypes.contains(.photoLive),
           let pairedVideoResource = resources.first(where: { $0.type == .pairedVideo }) {
            let pairedFilename = fallbackFilename(
                for: pairedVideoResource,
                localIdentifier: asset.localIdentifier,
                defaultExtension: "mov"
            )
            let preparedVideo = try await writeMultipartUploadFile(
                for: pairedVideoResource,
                filename: pairedFilename,
                deviceAssetId: "\(asset.localIdentifier)-lpvid-\(shaTag)",
                deviceId: deviceId,
                createdAt: createdAt,
                modifiedAt: modifiedAt,
                livePhotoVideoId: nil,
                visibility: "hidden"
            )
            defer { try? FileManager.default.removeItem(at: preparedVideo.fileURL) }
            do {
                videoUpload = try await client.uploadAssetMultipartFile(
                    fileURL: preparedVideo.fileURL,
                    boundary: preparedVideo.boundary,
                    checksumHex: preparedVideo.sha1Hex
                )
            } catch let error as ImmichClientError {
                if case .httpError(let statusCode, _) = error,
                   statusCode == 400 || statusCode == 422 {
                    let retryPrepared = try await writeMultipartUploadFile(
                        for: pairedVideoResource,
                        filename: pairedFilename,
                        deviceAssetId: "\(asset.localIdentifier)-lpvid-\(shaTag)",
                        deviceId: deviceId,
                        createdAt: createdAt,
                        modifiedAt: modifiedAt,
                        livePhotoVideoId: nil,
                        visibility: nil
                    )
                    defer { try? FileManager.default.removeItem(at: retryPrepared.fileURL) }
                    videoUpload = try await client.uploadAssetMultipartFile(
                        fileURL: retryPrepared.fileURL,
                        boundary: retryPrepared.boundary,
                        checksumHex: retryPrepared.sha1Hex
                    )
                } else {
                    throw error
                }
            }
        }

        let photoFilename = fallbackFilename(
            for: photoResource,
            localIdentifier: asset.localIdentifier,
            defaultExtension: "heic"
        )
        let preparedPhoto = try await writeMultipartUploadFile(
            for: photoResource,
            filename: photoFilename,
            deviceAssetId: "\(asset.localIdentifier)-orig-\(shaTag)",
            deviceId: deviceId,
            createdAt: createdAt,
            modifiedAt: modifiedAt,
            livePhotoVideoId: videoUpload?.id
        )
        defer { try? FileManager.default.removeItem(at: preparedPhoto.fileURL) }
        let photoUpload = try await client.uploadAssetMultipartFile(
            fileURL: preparedPhoto.fileURL,
            boundary: preparedPhoto.boundary,
            checksumHex: preparedPhoto.sha1Hex
        )
        return ImmichUploadResult(
            id: photoUpload.id,
            isDuplicate: photoUpload.isDuplicate && (videoUpload?.isDuplicate ?? true)
        )
    }
}
