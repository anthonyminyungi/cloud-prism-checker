import Foundation

nonisolated struct ImmichUploadResult: Sendable {
    let id: String
    let isDuplicate: Bool
}

nonisolated enum ImmichClientError: LocalizedError, Sendable {
    case invalidURL(String)
    case httpError(statusCode: Int, message: String)
    case decodingError(String)
    case networkError(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL(let raw):
            return "잘못된 Immich 서버 URL입니다: \(raw)"
        case .httpError(let statusCode, let message):
            if message.isEmpty {
                return "HTTP 오류 (\(statusCode))"
            }
            return "HTTP 오류 (\(statusCode)): \(message)"
        case .decodingError(let detail):
            return "응답 파싱 오류: \(detail)"
        case .networkError(let detail):
            return "네트워크 오류: \(detail)"
        }
    }
}

// MARK: - Private Decodable DTOs

private nonisolated enum FlexibleNextPage: Decodable, Sendable {
    case int(Int)
    case none

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .none
            return
        }
        if let intValue = try? container.decode(Int.self) {
            self = .int(intValue)
            return
        }
        if let stringValue = try? container.decode(String.self) {
            let trimmed = stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                self = .none
            } else if let parsed = Int(trimmed) {
                self = .int(parsed)
            } else {
                self = .none
            }
            return
        }
        self = .none
    }

    var pageNumber: Int? {
        switch self {
        case .int(let value): return value
        case .none: return nil
        }
    }
}

private nonisolated struct FlexibleInt64: Decodable, Sendable {
    let value: Int64?

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self.value = nil
            return
        }
        if let int64Value = try? container.decode(Int64.self) {
            self.value = int64Value
            return
        }
        if let doubleValue = try? container.decode(Double.self), doubleValue.isFinite {
            self.value = Int64(doubleValue)
            return
        }
        if let stringValue = try? container.decode(String.self) {
            let trimmed = stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if let parsed = Int64(trimmed) {
                self.value = parsed
                return
            }
            if let parsedDouble = Double(trimmed), parsedDouble.isFinite {
                self.value = Int64(parsedDouble)
                return
            }
        }
        self.value = nil
    }
}

private nonisolated struct FlexibleInt: Decodable, Sendable {
    let value: Int?

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self.value = nil
            return
        }
        if let intValue = try? container.decode(Int.self) {
            self.value = intValue
            return
        }
        if let doubleValue = try? container.decode(Double.self), doubleValue.isFinite {
            self.value = Int(doubleValue)
            return
        }
        if let stringValue = try? container.decode(String.self) {
            let trimmed = stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if let parsed = Int(trimmed) {
                self.value = parsed
                return
            }
            if let parsedDouble = Double(trimmed), parsedDouble.isFinite {
                self.value = Int(parsedDouble)
                return
            }
        }
        self.value = nil
    }
}

private nonisolated struct FlexibleDuration: Decodable, Sendable {
    let seconds: Double?

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self.seconds = nil
            return
        }
        if let stringValue = try? container.decode(String.self) {
            self.seconds = VisualVerifier.parseImmichDurationSeconds(stringValue)
            return
        }
        // Immich v3+ returns numeric duration in milliseconds (e.g. 40287 -> 40.287s).
        if let intValue = try? container.decode(Int64.self) {
            self.seconds = intValue > 0 ? Double(intValue) / 1000.0 : nil
            return
        }
        if let doubleValue = try? container.decode(Double.self), doubleValue.isFinite {
            self.seconds = doubleValue > 0 ? doubleValue / 1000.0 : nil
            return
        }
        self.seconds = nil
    }
}

private nonisolated struct MetadataSearchResponse: Decodable, Sendable {
    let assets: AssetSearchBucket
}

private nonisolated struct AssetSearchBucket: Decodable, Sendable {
    let items: [RawImmichAsset]
    let nextPage: FlexibleNextPage?
    let count: Int?
    let total: Int?
}

private nonisolated struct RawImmichAsset: Decodable, Sendable {
    let id: String
    let type: String?
    let checksum: String?
    let originalFileName: String?
    let fileCreatedAt: String?
    let isTrashed: Bool?
    let isOffline: Bool?
    let isArchived: Bool?
    let visibility: String?
    let livePhotoVideoId: String?
    let durationSeconds: Double?
    let exifInfo: RawExifInfo?

    enum CodingKeys: String, CodingKey {
        case id
        case type
        case checksum
        case originalFileName
        case fileCreatedAt
        case isTrashed
        case isOffline
        case isArchived
        case visibility
        case livePhotoVideoId
        case duration
        case exifInfo
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.type = try? container.decodeIfPresent(String.self, forKey: .type)
        self.checksum = try? container.decodeIfPresent(String.self, forKey: .checksum)
        self.originalFileName = try? container.decodeIfPresent(String.self, forKey: .originalFileName)
        self.fileCreatedAt = try? container.decodeIfPresent(String.self, forKey: .fileCreatedAt)
        self.isTrashed = try container.decodeIfPresent(Bool.self, forKey: .isTrashed)
        self.isOffline = try container.decodeIfPresent(Bool.self, forKey: .isOffline)
        self.isArchived = try? container.decodeIfPresent(Bool.self, forKey: .isArchived)
        self.visibility = try? container.decodeIfPresent(String.self, forKey: .visibility)
        self.livePhotoVideoId = try? container.decodeIfPresent(String.self, forKey: .livePhotoVideoId)
        self.durationSeconds = (try? container.decodeIfPresent(FlexibleDuration.self, forKey: .duration))?.seconds
        self.exifInfo = try? container.decodeIfPresent(RawExifInfo.self, forKey: .exifInfo)
    }
}

private nonisolated struct RawExifInfo: Decodable, Sendable {
    let dateTimeOriginal: String?
    let exifImageWidth: Int?
    let exifImageHeight: Int?
    let fileSizeInByte: Int64?

    enum CodingKeys: String, CodingKey {
        case dateTimeOriginal
        case exifImageWidth
        case exifImageHeight
        case fileSizeInByte
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.dateTimeOriginal = try? container.decodeIfPresent(String.self, forKey: .dateTimeOriginal)
        self.exifImageWidth = (try? container.decodeIfPresent(FlexibleInt.self, forKey: .exifImageWidth))?.value
        self.exifImageHeight = (try? container.decodeIfPresent(FlexibleInt.self, forKey: .exifImageHeight))?.value
        self.fileSizeInByte = (try? container.decodeIfPresent(FlexibleInt64.self, forKey: .fileSizeInByte))?.value
    }
}

private nonisolated struct MetadataSearchRequest: Encodable, Sendable {
    let isTrashed: Bool
    let type: String
    let withExif: Bool
    let withStacked: Bool?
    let size: Int
    let page: Int
    let visibility: String?

    enum CodingKeys: String, CodingKey {
        case isTrashed
        case type
        case withExif
        case withStacked
        case size
        case page
        case visibility
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(isTrashed, forKey: .isTrashed)
        try container.encode(type, forKey: .type)
        try container.encode(withExif, forKey: .withExif)
        if let withStacked {
            try container.encode(withStacked, forKey: .withStacked)
        }
        try container.encode(size, forKey: .size)
        try container.encode(page, forKey: .page)
        if let visibility {
            try container.encode(visibility, forKey: .visibility)
        }
    }
}

private nonisolated struct TestConnectionRequest: Encodable, Sendable {
    let page: Int
    let size: Int
}

private nonisolated struct AssetStatisticsResponse: Decodable, Sendable {
    let images: Int?
    let videos: Int?
    let total: Int?
}

private nonisolated struct UploadAssetResponse: Decodable, Sendable {
    let id: String
    let status: String?
    let duplicate: Bool?
}

// MARK: - Immich HTTP Client

actor ImmichClient {
    private static let maxThumbnailCacheEntries = 256
    private static let maxSingleVideoLookupEntries = 512

    let baseURL: URL
    private let apiKey: String
    private let session: URLSession
    private let uploadSession: URLSession
    private var thumbnailDataCache: [String: Data] = [:]
    private var thumbnailSignatureCache: [String: ImageSignature] = [:]
    private var singleVideoLookupCache: [String: ImmichAssetSummary?] = [:]

    init(serverURL: String, apiKey: String) throws {
        guard let normalized = VerificationUtils.normalizedServerURL(from: serverURL) else {
            throw ImmichClientError.invalidURL(serverURL)
        }
        self.baseURL = normalized
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 180
        config.waitsForConnectivity = false
        self.session = URLSession(configuration: config)

        let uploadConfig = URLSessionConfiguration.default
        uploadConfig.timeoutIntervalForRequest = 120
        uploadConfig.timeoutIntervalForResource = 3600
        uploadConfig.waitsForConnectivity = false
        self.uploadSession = URLSession(configuration: uploadConfig)
    }

    deinit {
        session.finishTasksAndInvalidate()
        uploadSession.finishTasksAndInvalidate()
    }

    func testConnection() async throws -> String {
        // 1) GET /api/server/ping
        let pingURL = baseURL.appendingPathComponent("api/server/ping")
        var pingRequest = URLRequest(url: pingURL)
        pingRequest.httpMethod = "GET"
        pingRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        if !apiKey.isEmpty {
            pingRequest.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        }

        let (pingData, pingResponse) = try await perform(pingRequest)
        guard (200...299).contains(pingResponse.statusCode) else {
            throw ImmichClientError.httpError(
                statusCode: pingResponse.statusCode,
                message: Self.extractBodyPreview(pingData)
            )
        }

        // 2) POST /api/search/metadata (page: 1, size: 1) for API Key verification
        let searchURL = baseURL.appendingPathComponent("api/search/metadata")
        var searchRequest = URLRequest(url: searchURL)
        searchRequest.httpMethod = "POST"
        searchRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        searchRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        searchRequest.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        searchRequest.httpBody = try JSONEncoder().encode(TestConnectionRequest(page: 1, size: 1))

        let (searchData, searchResponse) = try await perform(searchRequest)
        guard (200...299).contains(searchResponse.statusCode) else {
            let bodyPreview = Self.extractBodyPreview(searchData)
            if searchResponse.statusCode == 401 || searchResponse.statusCode == 403 {
                throw ImmichClientError.httpError(
                    statusCode: searchResponse.statusCode,
                    message: "API Key 인증 실패. 키 권한을 확인하세요."
                )
            }
            throw ImmichClientError.httpError(
                statusCode: searchResponse.statusCode,
                message: bodyPreview
            )
        }

        do {
            let decoded = try JSONDecoder().decode(MetadataSearchResponse.self, from: searchData)
            let pingText = String(data: pingData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? "pong"
            let sampleCount = decoded.assets.items.count
            return "연결 및 인증 성공 (ping: \(pingText), 샘플 응답: \(sampleCount)건)"
        } catch {
            throw ImmichClientError.decodingError(Self.describeDecodingError(error, data: searchData))
        }
    }

    /// Builds an active, online-only memory index from `POST /api/search/metadata`
    /// using 2 parallel lanes (IMAGE + VIDEO, including hidden Live Photo videos).
    /// Never calls `bulk-upload-check` because it treats trashed assets as duplicates.
    func buildActiveIndex(
        onProgress: @Sendable @escaping (IndexBuildProgress) -> Void
    ) async throws -> ImmichActiveIndex {
        let imageCombos: [SearchCombo] = [
            SearchCombo(mediaType: .image, visibility: nil, label: "사진 (타임라인)"),
            SearchCombo(mediaType: .image, visibility: "archive", label: "사진 (보관함)")
        ]
        let videoCombos: [SearchCombo] = [
            SearchCombo(mediaType: .video, visibility: nil, label: "동영상 (타임라인)"),
            SearchCombo(mediaType: .video, visibility: "archive", label: "동영상 (보관함)"),
            SearchCombo(mediaType: .video, visibility: "hidden", label: "동영상 (라이브포토/숨김)")
        ]

        let baseURL = self.baseURL
        let apiKey = self.apiKey
        let session = self.session
        let expectedTotal = await Self.fetchExpectedActiveTotal(
            baseURL: baseURL,
            apiKey: apiKey,
            session: session
        )
        let tracker = SharedProgressTracker(expectedTotal: expectedTotal)

        let laneResults = try await withThrowingTaskGroup(of: LaneResult.self) { group in
            group.addTask {
                try await Self.fetchLane(
                    isImageLane: true,
                    combos: imageCombos,
                    baseURL: baseURL,
                    apiKey: apiKey,
                    session: session,
                    tracker: tracker,
                    onProgress: onProgress
                )
            }
            group.addTask {
                try await Self.fetchLane(
                    isImageLane: false,
                    combos: videoCombos,
                    baseURL: baseURL,
                    apiKey: apiKey,
                    session: session,
                    tracker: tracker,
                    onProgress: onProgress
                )
            }

            var collected: [LaneResult] = []
            collected.reserveCapacity(2)
            for try await lane in group {
                collected.append(lane)
            }
            return collected
        }

        let estimatedTotal = laneResults.reduce(0) { $0 + $1.summaries.count }

        var byChecksumHex: [String: [ImmichAssetSummary]] = [:]
        var byId: [String: ImmichAssetSummary] = [:]
        var byStem: [String: [ImmichAssetSummary]] = [:]
        var byCaptureBucket: [Int64: [ImmichAssetSummary]] = [:]
        byChecksumHex.reserveCapacity(estimatedTotal)
        byId.reserveCapacity(estimatedTotal)
        byStem.reserveCapacity(estimatedTotal / 2 + 1)
        byCaptureBucket.reserveCapacity(estimatedTotal / 2 + 1)

        var totalActiveImages = 0
        var totalActiveVideos = 0
        var excludedTrashedOrOffline = 0
        var archiveQuerySupported = true
        var warnings: [String] = []

        for lane in laneResults {
            excludedTrashedOrOffline += lane.excludedCount
            if !lane.archiveQuerySupported {
                archiveQuerySupported = false
            }
            for warning in lane.warnings where !warnings.contains(warning) {
                warnings.append(warning)
            }

            for summary in lane.summaries {
                if byId[summary.id] != nil {
                    continue
                }
                byId[summary.id] = summary
                if let checksumHex = summary.checksumHex {
                    byChecksumHex[checksumHex, default: []].append(summary)
                }
                if !summary.normalizedStem.isEmpty {
                    byStem[summary.normalizedStem, default: []].append(summary)
                }
                if let captureDate = summary.captureDate {
                    let bucketKey = VerificationUtils.captureBucket(for: captureDate)
                    byCaptureBucket[bucketKey, default: []].append(summary)
                }
                if summary.type == ImmichMediaType.video.rawValue {
                    totalActiveVideos += 1
                } else {
                    totalActiveImages += 1
                }
            }
        }

        return ImmichActiveIndex(
            byChecksumHex: byChecksumHex,
            byId: byId,
            byStem: byStem,
            byCaptureBucket: byCaptureBucket,
            totalActiveImages: totalActiveImages,
            totalActiveVideos: totalActiveVideos,
            excludedTrashedOrOffline: excludedTrashedOrOffline,
            archiveQuerySupported: archiveQuerySupported,
            warnings: warnings
        )
    }

    private nonisolated struct SearchCombo: Sendable {
        let mediaType: ImmichMediaType
        let visibility: String?
        let label: String
    }

    private nonisolated struct LaneResult: Sendable {
        let summaries: [ImmichAssetSummary]
        let excludedCount: Int
        let archiveQuerySupported: Bool
        let warnings: [String]
    }

    private nonisolated enum PageFetchOutcome: Sendable {
        case success(AssetSearchBucket)
        case retryWithoutStacked
        case skipVisibility(visibility: String, reason: String)
    }

    private nonisolated static func fetchExpectedActiveTotal(
        baseURL: URL,
        apiKey: String,
        session: URLSession
    ) async -> Int? {
        guard var components = URLComponents(
            url: baseURL.appendingPathComponent("api/assets/statistics"),
            resolvingAgainstBaseURL: false
        ) else {
            return nil
        }
        components.queryItems = [URLQueryItem(name: "isTrashed", value: "false")]
        guard let url = components.url else { return nil }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")

        do {
            let (data, response) = try await perform(request, session: session)
            guard (200...299).contains(response.statusCode) else { return nil }
            let stats = try JSONDecoder().decode(AssetStatisticsResponse.self, from: data)
            let total = stats.total ?? ((stats.images ?? 0) + (stats.videos ?? 0))
            return total > 0 ? total : nil
        } catch {
            return nil
        }
    }

    private nonisolated final class SharedProgressTracker: @unchecked Sendable {
        private let lock = NSLock()
        private let expectedTotal: Int?
        private let clock = ContinuousClock()
        private let startedAt: ContinuousClock.Instant
        private var imagePhase = "사진 대기"
        private var imagePage = 0
        private var imageDone = false
        private var videoPhase = "동영상 대기"
        private var videoPage = 0
        private var videoDone = false
        private var scannedImages = 0
        private var scannedVideos = 0
        private var excludedCount = 0
        private var lastPageDurationMs = 0

        init(expectedTotal: Int?) {
            self.expectedTotal = expectedTotal
            self.startedAt = clock.now
        }

        func recordPage(
            isImageLane: Bool,
            phase: String,
            page: Int,
            addedImages: Int,
            addedVideos: Int,
            addedExcluded: Int,
            durationMs: Int
        ) -> IndexBuildProgress {
            lock.lock()
            defer { lock.unlock() }

            if isImageLane {
                imagePhase = phase
                imagePage = page
            } else {
                videoPhase = phase
                videoPage = page
            }
            scannedImages += addedImages
            scannedVideos += addedVideos
            excludedCount += addedExcluded
            lastPageDurationMs = durationMs

            return makeSnapshot(currentPage: page)
        }

        func markLaneFinished(isImageLane: Bool) -> IndexBuildProgress {
            lock.lock()
            defer { lock.unlock() }

            if isImageLane {
                imageDone = true
                imagePhase = "사진 완료"
            } else {
                videoDone = true
                videoPhase = "동영상 완료"
            }
            return makeSnapshot(currentPage: max(imagePage, videoPage))
        }

        private func makeSnapshot(currentPage: Int) -> IndexBuildProgress {
            let imageText = imageDone ? imagePhase : (imagePage > 0 ? "\(imagePhase) p.\(imagePage)" : imagePhase)
            let videoText = videoDone ? videoPhase : (videoPage > 0 ? "\(videoPhase) p.\(videoPage)" : videoPhase)
            let elapsed = startedAt.duration(to: clock.now)
            let elapsedSeconds = max(0, Int(elapsed.components.seconds))
            return IndexBuildProgress(
                phaseLabel: "\(imageText) · \(videoText)",
                scannedImages: scannedImages,
                scannedVideos: scannedVideos,
                excludedCount: excludedCount,
                expectedTotal: expectedTotal,
                currentPage: currentPage,
                lastPageDurationMs: lastPageDurationMs,
                elapsedSeconds: elapsedSeconds
            )
        }
    }

    private nonisolated static func fetchLane(
        isImageLane: Bool,
        combos: [SearchCombo],
        baseURL: URL,
        apiKey: String,
        session: URLSession,
        tracker: SharedProgressTracker,
        onProgress: @Sendable @escaping (IndexBuildProgress) -> Void
    ) async throws -> LaneResult {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let clock = ContinuousClock()
        let pageSize = 1000

        var summaries: [ImmichAssetSummary] = []
        var seenIDs = Set<String>()
        var excludedCount = 0
        var archiveQuerySupported = true
        var warnings: [String] = []

        for combo in combos {
            var page = 1
            var useWithStacked = true
            var comboSeenIDs = Set<String>()

            pageLoop: while true {
                try Task.checkCancellation()

                let started = clock.now
                let outcome = try await fetchMetadataPage(
                    baseURL: baseURL,
                    apiKey: apiKey,
                    session: session,
                    encoder: encoder,
                    decoder: decoder,
                    type: combo.mediaType.rawValue,
                    visibility: combo.visibility,
                    page: page,
                    size: pageSize,
                    withStacked: useWithStacked
                )
                let elapsed = started.duration(to: clock.now)
                let elapsedMs = max(
                    0,
                    Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
                )

                switch outcome {
                case .success(let bucket):
                    var addedImages = 0
                    var addedVideos = 0
                    var addedExcluded = 0
                    var newInCombo = 0

                    for item in bucket.items {
                        if comboSeenIDs.insert(item.id).inserted {
                            newInCombo += 1
                        }

                        // Fail-closed safety filter: trashed, unknown-trashed, or offline assets must NEVER enter the active index.
                        if item.isTrashed != false || item.isOffline == true {
                            excludedCount += 1
                            addedExcluded += 1
                            continue
                        }

                        if !seenIDs.insert(item.id).inserted {
                            continue
                        }

                        let resolvedType = (item.type ?? combo.mediaType.rawValue).uppercased()
                        let checksumHex = VerificationUtils.normalizeChecksumToHex(item.checksum)
                        let fileName = item.originalFileName ?? item.id
                        let stem = VerificationUtils.normalizeFilenameStem(item.originalFileName)
                        let captureDate = VerificationUtils.parseImmichDate(item.exifInfo?.dateTimeOriginal)
                            ?? VerificationUtils.parseImmichDate(item.fileCreatedAt)
                        let isArchived = (item.isArchived == true)
                            || (item.visibility?.lowercased() == "archive")
                            || (combo.visibility == "archive")

                        summaries.append(
                            ImmichAssetSummary(
                                id: item.id,
                                type: resolvedType,
                                checksumHex: checksumHex,
                                originalFileName: fileName,
                                normalizedStem: stem,
                                captureDate: captureDate,
                                fileSizeInBytes: item.exifInfo?.fileSizeInByte,
                                width: item.exifInfo?.exifImageWidth,
                                height: item.exifInfo?.exifImageHeight,
                                durationSeconds: item.durationSeconds,
                                livePhotoVideoId: item.livePhotoVideoId,
                                isArchived: isArchived
                            )
                        )

                        if resolvedType == ImmichMediaType.video.rawValue {
                            addedVideos += 1
                        } else {
                            addedImages += 1
                        }
                    }

                    let progress = tracker.recordPage(
                        isImageLane: isImageLane,
                        phase: combo.label,
                        page: page,
                        addedImages: addedImages,
                        addedVideos: addedVideos,
                        addedExcluded: addedExcluded,
                        durationMs: elapsedMs
                    )
                    onProgress(progress)

                    if !bucket.items.isEmpty && newInCombo == 0 {
                        let reason = "\(combo.label)에서 중복 페이지가 반복되어 조회를 안전 종료했습니다."
                        if !warnings.contains(reason) {
                            warnings.append(reason)
                        }
                        break pageLoop
                    }

                    if let nextPage = bucket.nextPage?.pageNumber,
                       nextPage > page,
                       !bucket.items.isEmpty {
                        page = nextPage
                    } else {
                        break pageLoop
                    }

                case .retryWithoutStacked:
                    if useWithStacked {
                        useWithStacked = false
                        continue pageLoop
                    }
                    break pageLoop

                case .skipVisibility(let visibility, let reason):
                    if visibility == "archive" {
                        archiveQuerySupported = false
                    }
                    if !warnings.contains(reason) {
                        warnings.append(reason)
                    }
                    break pageLoop
                }
            }
        }

        onProgress(tracker.markLaneFinished(isImageLane: isImageLane))

        return LaneResult(
            summaries: summaries,
            excludedCount: excludedCount,
            archiveQuerySupported: archiveQuerySupported,
            warnings: warnings
        )
    }

    private nonisolated static func fetchMetadataPage(
        baseURL: URL,
        apiKey: String,
        session: URLSession,
        encoder: JSONEncoder,
        decoder: JSONDecoder,
        type: String,
        visibility: String?,
        page: Int,
        size: Int,
        withStacked: Bool
    ) async throws -> PageFetchOutcome {
        let searchURL = baseURL.appendingPathComponent("api/search/metadata")
        var request = URLRequest(url: searchURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")

        let payload = MetadataSearchRequest(
            isTrashed: false,
            type: type,
            withExif: true,
            withStacked: withStacked ? true : nil,
            size: size,
            page: page,
            visibility: visibility
        )
        request.httpBody = try encoder.encode(payload)

        let (data, response) = try await perform(request, session: session)

        if (200...299).contains(response.statusCode) {
            do {
                let decoded = try decoder.decode(MetadataSearchResponse.self, from: data)
                return .success(decoded.assets)
            } catch {
                throw ImmichClientError.decodingError(describeDecodingError(error, data: data))
            }
        }

        if page == 1 && (response.statusCode == 400 || response.statusCode == 422) {
            if withStacked {
                return .retryWithoutStacked
            }
            if let visibility {
                return .skipVisibility(
                    visibility: visibility,
                    reason: "서버가 visibility=\(visibility) 필터를 지원하지 않아 해당 조회를 건너뛰었습니다."
                )
            }
        }

        throw ImmichClientError.httpError(
            statusCode: response.statusCode,
            message: extractBodyPreview(data)
        )
    }

    // MARK: - Raw Original Asset Upload (POST /api/assets)

    func uploadAssetMultipartFile(
        fileURL: URL,
        boundary: String,
        checksumHex: String? = nil
    ) async throws -> ImmichUploadResult {
        let uploadURL = baseURL.appendingPathComponent("api/assets")
        var request = URLRequest(url: uploadURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        if let checksumHex, !checksumHex.isEmpty {
            request.setValue(checksumHex, forHTTPHeaderField: "x-immich-checksum")
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await uploadSession.upload(for: request, fromFile: fileURL)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw ImmichClientError.networkError(error.localizedDescription)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw ImmichClientError.networkError("HTTP 응답을 확인할 수 없습니다.")
        }

        if httpResponse.statusCode == 401 || httpResponse.statusCode == 403 {
            throw ImmichClientError.httpError(
                statusCode: httpResponse.statusCode,
                message: "API Key에 업로드 권한(asset.upload)이 없습니다. Immich에서 API Key 권한을 확인하세요."
            )
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            throw ImmichClientError.httpError(
                statusCode: httpResponse.statusCode,
                message: Self.extractBodyPreview(data)
            )
        }

        do {
            let decoded = try JSONDecoder().decode(UploadAssetResponse.self, from: data)
            let isDup = (decoded.duplicate == true) || (decoded.status?.lowercased() == "duplicate")
            return ImmichUploadResult(id: decoded.id, isDuplicate: isDup)
        } catch {
            throw ImmichClientError.decodingError(Self.describeDecodingError(error, data: data))
        }
    }

    // MARK: - Single-Asset Active Video Lookup (Fail-Closed Live Photo Fallback)

    func fetchActiveOnlineVideoSummary(assetId: String) async throws -> ImmichAssetSummary? {
        let trimmedID = assetId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else { return nil }
        if let cached = singleVideoLookupCache[trimmedID] {
            return cached
        }

        let assetURL = baseURL
            .appendingPathComponent("api")
            .appendingPathComponent("assets")
            .appendingPathComponent(trimmedID)
        var request = URLRequest(url: assetURL)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")

        func cacheResult(_ summary: ImmichAssetSummary?) {
            if singleVideoLookupCache.count >= Self.maxSingleVideoLookupEntries {
                singleVideoLookupCache.removeAll(keepingCapacity: true)
            }
            singleVideoLookupCache[trimmedID] = summary
        }

        do {
            let (data, response) = try await Self.perform(request, session: session)
            guard (200...299).contains(response.statusCode) else {
                if response.statusCode == 404 || response.statusCode == 400 || response.statusCode == 422 {
                    cacheResult(nil)
                }
                return nil
            }
            let item = try JSONDecoder().decode(RawImmichAsset.self, from: data)
            let resolvedType = (item.type ?? "").uppercased()
            // Fail-Closed: require explicit isTrashed == false, non-offline, and VIDEO type.
            guard item.isTrashed == false,
                  item.isOffline != true,
                  resolvedType == ImmichMediaType.video.rawValue else {
                cacheResult(nil)
                return nil
            }

            let checksumHex = VerificationUtils.normalizeChecksumToHex(item.checksum)
            let fileName = item.originalFileName ?? item.id
            let stem = VerificationUtils.normalizeFilenameStem(item.originalFileName)
            let captureDate = VerificationUtils.parseImmichDate(item.exifInfo?.dateTimeOriginal)
                ?? VerificationUtils.parseImmichDate(item.fileCreatedAt)
            let isArchived = (item.isArchived == true)
                || (item.visibility?.lowercased() == "archive")

            let summary = ImmichAssetSummary(
                id: item.id,
                type: resolvedType,
                checksumHex: checksumHex,
                originalFileName: fileName,
                normalizedStem: stem,
                captureDate: captureDate,
                fileSizeInBytes: item.exifInfo?.fileSizeInByte,
                width: item.exifInfo?.exifImageWidth,
                height: item.exifInfo?.exifImageHeight,
                durationSeconds: item.durationSeconds,
                livePhotoVideoId: item.livePhotoVideoId,
                isArchived: isArchived
            )
            cacheResult(summary)
            return summary
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
    }

    // MARK: - Thumbnail Fetch & Perceptual Signature Cache

    private func fetchAssetImageBytes(assetId: String, size: String) async -> Data? {
        let thumbnailURL = baseURL
            .appendingPathComponent("api")
            .appendingPathComponent("assets")
            .appendingPathComponent(assetId)
            .appendingPathComponent("thumbnail")
        guard var components = URLComponents(
            url: thumbnailURL,
            resolvingAgainstBaseURL: false
        ) else {
            return nil
        }
        components.queryItems = [URLQueryItem(name: "size", value: size)]
        guard let url = components.url else { return nil }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")

        do {
            let (data, response) = try await Self.perform(request, session: session)
            guard (200...299).contains(response.statusCode), !data.isEmpty else {
                return nil
            }
            return data
        } catch {
            return nil
        }
    }

    func fetchThumbnailData(assetId: String) async -> Data? {
        let trimmedID = assetId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else { return nil }
        if let cached = thumbnailDataCache[trimmedID] {
            return cached
        }

        guard let data = await fetchAssetImageBytes(assetId: trimmedID, size: "thumbnail") else {
            return nil
        }
        if thumbnailDataCache.count >= Self.maxThumbnailCacheEntries {
            thumbnailDataCache.removeAll(keepingCapacity: true)
        }
        thumbnailDataCache[trimmedID] = data
        return data
    }

    func fetchThumbnailSignature(assetId: String) async -> ImageSignature? {
        guard !Task.isCancelled else { return nil }
        let trimmedID = assetId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else { return nil }
        if let cached = thumbnailSignatureCache[trimmedID] {
            return cached
        }

        var signature: ImageSignature?
        if let previewData = await fetchAssetImageBytes(assetId: trimmedID, size: "preview") {
            signature = await Task.detached(priority: .userInitiated) {
                VisualVerifier.decodeImageSignature(from: previewData)
            }.value
        }

        if signature == nil {
            guard !Task.isCancelled else { return nil }
            if let thumbData = await fetchThumbnailData(assetId: trimmedID) {
                signature = await Task.detached(priority: .userInitiated) {
                    VisualVerifier.decodeImageSignature(from: thumbData)
                }.value
            }
        }

        guard !Task.isCancelled, let signature else { return nil }
        if thumbnailSignatureCache.count >= Self.maxThumbnailCacheEntries {
            thumbnailSignatureCache.removeAll(keepingCapacity: true)
        }
        thumbnailSignatureCache[trimmedID] = signature
        return signature
    }

    private func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await Self.perform(request, session: session)
    }

    private nonisolated static func perform(
        _ request: URLRequest,
        session: URLSession
    ) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                throw ImmichClientError.networkError("HTTP 응답을 확인할 수 없습니다.")
            }
            return (data, httpResponse)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as ImmichClientError {
            throw error
        } catch {
            throw ImmichClientError.networkError(error.localizedDescription)
        }
    }

    private nonisolated static func describeDecodingError(_ error: Error, data: Data) -> String {
        let preview = extractBodyPreview(data)
        let previewSuffix = preview.isEmpty ? "" : " | 응답: \(String(preview.prefix(160)))"

        guard let decodingError = error as? DecodingError else {
            return "\(error.localizedDescription)\(previewSuffix)"
        }

        func formatPath(_ path: [CodingKey]) -> String {
            path.isEmpty ? "<root>" : path.map { key in
                if let index = key.intValue {
                    return "[\(index)]"
                }
                return key.stringValue
            }.joined(separator: ".")
        }

        switch decodingError {
        case .typeMismatch(let type, let context):
            return "타입 불일치(\(type)) @ \(formatPath(context.codingPath)): \(context.debugDescription)\(previewSuffix)"
        case .valueNotFound(let type, let context):
            return "값 누락(\(type)) @ \(formatPath(context.codingPath)): \(context.debugDescription)\(previewSuffix)"
        case .keyNotFound(let key, let context):
            return "키 누락(\(key.stringValue)) @ \(formatPath(context.codingPath)): \(context.debugDescription)\(previewSuffix)"
        case .dataCorrupted(let context):
            return "데이터 손상 @ \(formatPath(context.codingPath)): \(context.debugDescription)\(previewSuffix)"
        @unknown default:
            return "\(decodingError.localizedDescription)\(previewSuffix)"
        }
    }

    private nonisolated static func extractBodyPreview(_ data: Data) -> String {
        guard !data.isEmpty,
              let text = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            return ""
        }
        return String(text.prefix(200))
    }
}
