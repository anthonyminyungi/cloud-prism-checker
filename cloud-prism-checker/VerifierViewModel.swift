import Combine
import Foundation
import Photos
import SwiftUI
import UIKit

enum AppTab: Int, Hashable {
    case settings = 0
    case snapshot = 1
    case verify = 2
    case results = 3
}

enum ScanPhase: Equatable {
    case idle
    case buildingIndex
    case verifyingPhotos
    case completed
    case cancelled
    case failed(String)

    var isRunning: Bool {
        switch self {
        case .buildingIndex, .verifyingPhotos:
            return true
        case .idle, .completed, .cancelled, .failed:
            return false
        }
    }
}

private nonisolated enum PhotoActionError: LocalizedError, Sendable {
    case albumRequestFailed(String)

    var errorDescription: String? {
        switch self {
        case .albumRequestFailed(let title):
            return "'\(title)' 앨범 변경 요청을 생성할 수 없습니다. 사진 보관함 권한을 확인하세요."
        }
    }
}

private nonisolated final class IntBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Int = 0

    func set(_ value: Int) {
        lock.lock()
        storage = value
        lock.unlock()
    }

    func get() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

private nonisolated final class ErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Error?

    func set(_ error: Error) {
        lock.lock()
        storage = error
        lock.unlock()
    }

    func get() -> Error? {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

@MainActor
final class VerifierViewModel: ObservableObject {
    private static let serverURLDefaultsKey = "immich_server_url"
    private static let maxConcurrentHashing = 3

    // Navigation
    @Published var selectedTab: AppTab = .settings

    // Step 0: Settings
    @Published var serverURL: String
    @Published var apiKey: String
    @Published var isTestingConnection = false
    @Published var connectionStatusMessage: String?
    @Published var connectionSucceeded: Bool?

    // Photos permission
    @Published var photoAuthStatus: PHAuthorizationStatus

    // Step 1: Snapshot
    @Published var baselineSnapshot: BaselineSnapshot?
    @Published var verifyEntireLibrary: Bool = false
    @Published var currentLibraryCount: Int = 0
    @Published var pendingDeltaCount: Int = 0
    @Published var isUpdatingSnapshot = false
    @Published var snapshotMessage: String?
    @Published var snapshotError: String?

    // Step 2 & 3: Verification pipeline
    @Published var isScanning = false
    @Published var scanPhase: ScanPhase = .idle
    @Published var indexProgress: IndexBuildProgress?
    @Published var lastIndexSummary: ImmichIndexStats?
    @Published var totalTargets: Int = 0
    @Published var processedTargets: Int = 0
    @Published var currentFilename: String = ""
    @Published var results: [VerifiedAssetResult] = []
    @Published private(set) var resultsByCategory: [VerificationCategory: [VerifiedAssetResult]] = [:]
    @Published private(set) var categoryCounts: [VerificationCategory: Int] = [:]
    @Published private(set) var categoryBytes: [VerificationCategory: Int64] = [:]
    @Published var selectedMetadataIDs: Set<String> = []
    @Published var reportFile: JSONReportFile?

    // Step 4: Actions & feedback
    @Published var isPerformingPhotoAction = false
    @Published var uploadProgressText: String?
    @Published var actionMessage: String?
    @Published var actionError: String?

    private var scanTask: Task<Void, Never>?
    private var uploadTask: Task<Void, Never>?
    private var activeScanID: UUID?
    private var activeClient: ImmichClient?
    private var activeClientAPIKey: String = ""
    private var lastScanServerURL: String = ""
    private var lastScanEntireLibrary: Bool = false
    private var refreshGeneration: Int = 0
    private var reportGeneration: Int = 0

    init() {
        self.serverURL = UserDefaults.standard.string(forKey: Self.serverURLDefaultsKey) ?? ""
        self.apiKey = KeychainHelper.load() ?? ""
        self.photoAuthStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        self.baselineSnapshot = SnapshotStore.load()

        if hasPhotoReadAccess {
            refreshLibraryCounts()
        }
    }

    var hasPhotoReadAccess: Bool {
        photoAuthStatus == .authorized || photoAuthStatus == .limited
    }

    var canStartVerification: Bool {
        guard !isScanning, !isPerformingPhotoAction, !isUpdatingSnapshot else { return false }
        guard VerificationUtils.normalizedServerURL(from: serverURL) != nil else { return false }
        guard !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        if !verifyEntireLibrary && baselineSnapshot == nil {
            return false
        }
        return true
    }

    var targetCountEstimate: Int {
        verifyEntireLibrary ? currentLibraryCount : pendingDeltaCount
    }

    // MARK: - Settings

    func saveSettings() {
        let trimmedURL = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        UserDefaults.standard.set(trimmedURL, forKey: Self.serverURLDefaultsKey)

        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedKey.isEmpty {
            KeychainHelper.delete()
        } else {
            do {
                try KeychainHelper.save(apiKey: trimmedKey)
            } catch {
                connectionSucceeded = false
                connectionStatusMessage = error.localizedDescription
            }
        }

        if let existing = activeClient,
           existing.baseURL != VerificationUtils.normalizedServerURL(from: trimmedURL) || activeClientAPIKey != trimmedKey {
            activeClient = nil
            activeClientAPIKey = ""
        }
    }

    func testConnection() {
        guard !isTestingConnection else { return }
        saveSettings()
        connectionStatusMessage = nil
        connectionSucceeded = nil

        let trimmedURL = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)

        guard VerificationUtils.normalizedServerURL(from: trimmedURL) != nil else {
            connectionSucceeded = false
            connectionStatusMessage = "유효한 HTTP/HTTPS 서버 URL을 입력하세요. (예: http://192.168.1.100:2283)"
            return
        }
        guard !trimmedKey.isEmpty else {
            connectionSucceeded = false
            connectionStatusMessage = "Immich API Key를 입력하세요."
            return
        }

        isTestingConnection = true
        Task {
            defer { isTestingConnection = false }
            do {
                let client = try ImmichClient(serverURL: trimmedURL, apiKey: trimmedKey)
                let message = try await client.testConnection()
                connectionSucceeded = true
                connectionStatusMessage = message
            } catch {
                connectionSucceeded = false
                connectionStatusMessage = error.localizedDescription
            }
        }
    }

    // MARK: - Photos Authorization & Fetch

    func refreshPhotoAuthStatus() {
        photoAuthStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if hasPhotoReadAccess && !isScanning {
            refreshLibraryCounts()
        }
    }

    @discardableResult
    func requestPhotoAccess() async -> Bool {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        photoAuthStatus = status
        let granted = (status == .authorized || status == .limited)
        if granted && !isScanning {
            refreshLibraryCounts()
        }
        return granted
    }

    nonisolated private static func fetchAllAssetBoxes() -> [AssetBox] {
        let options = PHFetchOptions()
        options.predicate = NSPredicate(
            format: "mediaType == %d OR mediaType == %d",
            PHAssetMediaType.image.rawValue,
            PHAssetMediaType.video.rawValue
        )
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]

        let fetchResult = PHAsset.fetchAssets(with: options)
        var boxes: [AssetBox] = []
        boxes.reserveCapacity(fetchResult.count)
        fetchResult.enumerateObjects { asset, _, _ in
            boxes.append(AssetBox(asset))
        }
        return boxes
    }

    nonisolated private static func fetchAllLocalIdentifiers() -> [String] {
        let options = PHFetchOptions()
        options.predicate = NSPredicate(
            format: "mediaType == %d OR mediaType == %d",
            PHAssetMediaType.image.rawValue,
            PHAssetMediaType.video.rawValue
        )

        let fetchResult = PHAsset.fetchAssets(with: options)
        var ids: [String] = []
        ids.reserveCapacity(fetchResult.count)
        fetchResult.enumerateObjects { asset, _, _ in
            ids.append(asset.localIdentifier)
        }
        return ids
    }

    func refreshLibraryCounts() {
        guard hasPhotoReadAccess else {
            currentLibraryCount = 0
            pendingDeltaCount = 0
            return
        }

        refreshGeneration += 1
        let gen = refreshGeneration
        let snapshotIDs = baselineSnapshot?.assetIdentifiers

        Task.detached(priority: .utility) { [weak self] in
            let ids = Self.fetchAllLocalIdentifiers()
            let total = ids.count
            let delta: Int
            if let snapshotIDs {
                var count = 0
                for id in ids where !snapshotIDs.contains(id) {
                    count += 1
                }
                delta = count
            } else {
                delta = 0
            }

            await MainActor.run { [weak self] in
                guard let self, self.refreshGeneration == gen else { return }
                self.currentLibraryCount = total
                self.pendingDeltaCount = delta
            }
        }
    }

    // MARK: - Step 1: Snapshot

    func saveCurrentSnapshot() async {
        guard !isScanning, !isUpdatingSnapshot else { return }
        snapshotMessage = nil
        snapshotError = nil
        isUpdatingSnapshot = true
        defer { isUpdatingSnapshot = false }

        if !hasPhotoReadAccess {
            let granted = await requestPhotoAccess()
            guard granted else {
                snapshotError = "사진 보관함 접근 권한이 필요합니다. 설정 앱에서 권한을 허용해주세요."
                return
            }
        }

        do {
            let snapshot = try await Task.detached(priority: .userInitiated) {
                let identifiers = Set(Self.fetchAllLocalIdentifiers())
                let snap = BaselineSnapshot(createdAt: Date(), assetIdentifiers: identifiers)
                try SnapshotStore.save(snap)
                return snap
            }.value

            refreshGeneration += 1
            baselineSnapshot = snapshot
            currentLibraryCount = snapshot.assetIdentifiers.count
            pendingDeltaCount = 0
            snapshotMessage = "기준 스냅샷이 저장되었습니다. (\(snapshot.assetIdentifiers.count)개 항목)"
        } catch {
            snapshotError = "스냅샷 저장 실패: \(error.localizedDescription)"
        }
    }

    func clearSnapshot() {
        guard !isScanning, !isUpdatingSnapshot else { return }
        snapshotMessage = nil
        snapshotError = nil
        do {
            try SnapshotStore.delete()
            refreshGeneration += 1
            baselineSnapshot = nil
            pendingDeltaCount = 0
            snapshotMessage = "저장된 기준 스냅샷을 삭제했습니다."
        } catch {
            snapshotError = "스냅샷 삭제 실패: \(error.localizedDescription)"
        }
    }

    // MARK: - Step 2 & 3: Verification Pipeline

    func startVerification() {
        guard !isScanning, !isPerformingPhotoAction, !isUpdatingSnapshot else { return }
        saveSettings()
        actionMessage = nil
        actionError = nil

        let trimmedURL = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)

        guard VerificationUtils.normalizedServerURL(from: trimmedURL) != nil else {
            scanPhase = .failed("유효한 Immich 서버 URL을 설정 탭에서 입력하세요.")
            return
        }
        guard !trimmedKey.isEmpty else {
            scanPhase = .failed("Immich API Key를 설정 탭에서 입력하세요.")
            return
        }
        if !verifyEntireLibrary && baselineSnapshot == nil {
            scanPhase = .failed("기준 스냅샷이 없습니다. 스냅샷 탭에서 먼저 저장하거나 '전체 보관함 대상 검증'을 켜세요.")
            return
        }

        let runID = UUID()
        let entireLibrarySnapshot = verifyEntireLibrary
        let baseline = baselineSnapshot

        activeScanID = runID
        isScanning = true
        scanPhase = .buildingIndex
        indexProgress = nil
        lastIndexSummary = nil
        totalTargets = 0
        processedTargets = 0
        currentFilename = ""
        resetResults()
        selectedMetadataIDs = []
        reportFile = nil
        lastScanServerURL = trimmedURL
        lastScanEntireLibrary = entireLibrarySnapshot
        UIApplication.shared.isIdleTimerDisabled = true

        scanTask = Task { [weak self] in
            guard let self else { return }
            await self.runVerificationFlow(
                runID: runID,
                serverURL: trimmedURL,
                apiKey: trimmedKey,
                entireLibrary: entireLibrarySnapshot,
                snapshot: baseline
            )
        }
    }

    func cancelVerification() {
        activeScanID = nil
        let taskToCancel = scanTask
        scanTask = nil
        taskToCancel?.cancel()
        UIApplication.shared.isIdleTimerDisabled = false
        if isScanning {
            isScanning = false
            scanPhase = .cancelled
        }
    }

    func handleScenePhaseChange(_ newPhase: ScenePhase) {
        switch newPhase {
        case .active:
            refreshPhotoAuthStatus()
            UIApplication.shared.isIdleTimerDisabled = isScanning || (uploadProgressText != nil)
        case .background:
            UIApplication.shared.isIdleTimerDisabled = false
        case .inactive:
            break
        @unknown default:
            break
        }
    }

    private func runVerificationFlow(
        runID: UUID,
        serverURL: String,
        apiKey: String,
        entireLibrary: Bool,
        snapshot: BaselineSnapshot?
    ) async {
        defer {
            if activeScanID == runID {
                activeScanID = nil
                UIApplication.shared.isIdleTimerDisabled = false
                isScanning = false
                scanTask = nil
            }
        }

        if !hasPhotoReadAccess {
            let granted = await requestPhotoAccess()
            guard activeScanID == runID else { return }
            guard granted else {
                scanPhase = .failed("사진 보관함 접근 권한이 허용되지 않았습니다.")
                return
            }
        }

        do {
            // Phase 2: Build active, online-only Immich index (2 parallel lanes)
            let client = try ImmichClient(serverURL: serverURL, apiKey: apiKey)
            activeClient = client
            activeClientAPIKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            let activeIndex = try await client.buildActiveIndex { [weak self] progress in
                Task { @MainActor [weak self] in
                    guard let self, self.activeScanID == runID else { return }
                    self.indexProgress = progress
                }
            }
            try Task.checkCancellation()
            guard activeScanID == runID else { return }
            lastIndexSummary = activeIndex.stats

            // Phase 3: Gather target iOS assets off MainActor
            scanPhase = .verifyingPhotos
            let snapshotIDs = snapshot?.assetIdentifiers
            let (allCount, targetBoxes) = await Task.detached(priority: .userInitiated) {
                let allBoxes = Self.fetchAllAssetBoxes()
                let filtered: [AssetBox]
                if entireLibrary {
                    filtered = allBoxes
                } else if let snapshotIDs {
                    filtered = allBoxes.filter { !snapshotIDs.contains($0.asset.localIdentifier) }
                } else {
                    filtered = []
                }
                return (allBoxes.count, filtered)
            }.value

            try Task.checkCancellation()
            guard activeScanID == runID else { return }

            currentLibraryCount = allCount
            if !entireLibrary {
                pendingDeltaCount = targetBoxes.count
            }
            totalTargets = targetBoxes.count

            if targetBoxes.isEmpty {
                rebuildReport(serverURL: serverURL, entireLibrary: entireLibrary, indexStats: activeIndex.stats)
                scanPhase = .completed
                return
            }

            // Bounded concurrency streaming SHA-1 verification (max 3 concurrent)
            try await withThrowingTaskGroup(of: VerifiedAssetResult.self) { group in
                var nextIndex = 0
                let initialCount = min(Self.maxConcurrentHashing, targetBoxes.count)

                for _ in 0..<initialCount {
                    let box = targetBoxes[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        try await PhotoHasher.verifyAsset(box, against: activeIndex, client: client)
                    }
                }

                while let result = try await group.next() {
                    try Task.checkCancellation()
                    guard activeScanID == runID else {
                        group.cancelAll()
                        return
                    }

                    appendResult(result)
                    processedTargets += 1
                    currentFilename = result.filename

                    if nextIndex < targetBoxes.count {
                        let box = targetBoxes[nextIndex]
                        nextIndex += 1
                        group.addTask {
                            try await PhotoHasher.verifyAsset(box, against: activeIndex, client: client)
                        }
                    }
                }
            }

            guard activeScanID == runID else { return }
            rebuildReport(serverURL: serverURL, entireLibrary: entireLibrary, indexStats: activeIndex.stats)
            scanPhase = .completed
            selectedTab = .results
        } catch is CancellationError {
            if activeScanID == runID {
                scanPhase = .cancelled
            }
        } catch {
            if activeScanID == runID {
                scanPhase = .failed(error.localizedDescription)
            }
        }
    }

    // MARK: - Results Helpers (O(1) cached tallies)

    private func resetResults() {
        results = []
        resultsByCategory = [:]
        categoryCounts = [:]
        categoryBytes = [:]
    }

    private func appendResult(_ item: VerifiedAssetResult) {
        results.append(item)
        resultsByCategory[item.category, default: []].append(item)
        categoryCounts[item.category, default: 0] += 1
        categoryBytes[item.category, default: 0] += item.byteSize
    }

    private func removeResults(withIDs ids: Set<String>) {
        var newGrouped: [VerificationCategory: [VerifiedAssetResult]] = [:]
        var newCounts: [VerificationCategory: Int] = [:]
        var newBytes: [VerificationCategory: Int64] = [:]
        results.removeAll { ids.contains($0.localIdentifier) }
        for item in results {
            newGrouped[item.category, default: []].append(item)
            newCounts[item.category, default: 0] += 1
            newBytes[item.category, default: 0] += item.byteSize
        }
        resultsByCategory = newGrouped
        categoryCounts = newCounts
        categoryBytes = newBytes
    }

    func results(for category: VerificationCategory) -> [VerifiedAssetResult] {
        resultsByCategory[category] ?? []
    }

    func count(for category: VerificationCategory) -> Int {
        categoryCounts[category] ?? 0
    }

    func totalBytes(for category: VerificationCategory) -> Int64 {
        categoryBytes[category] ?? 0
    }

    func toggleMetadataSelection(_ id: String) {
        if selectedMetadataIDs.contains(id) {
            selectedMetadataIDs.remove(id)
        } else {
            selectedMetadataIDs.insert(id)
        }
    }

    func selectAllMetadata() {
        selectedMetadataIDs = Set(results(for: .metadataMatch).map(\.localIdentifier))
    }

    func selectVisuallySafeMetadata() {
        selectedMetadataIDs = Set(
            results(for: .metadataMatch)
                .filter { $0.visualVerifiedSafe && $0.guardWarnings.isEmpty }
                .map(\.localIdentifier)
        )
    }

    func clearMetadataSelection() {
        selectedMetadataIDs.removeAll()
    }

    func loadImmichThumbnail(assetId: String) async -> UIImage? {
        guard let client = activeClient else { return nil }
        guard let data = await client.fetchThumbnailData(assetId: assetId) else { return nil }
        return UIImage(data: data)
    }

    private func rebuildReport(
        serverURL: String,
        entireLibrary: Bool,
        indexStats: ImmichIndexStats?
    ) {
        reportGeneration += 1
        let gen = reportGeneration
        reportFile = nil

        let summaryDict: [String: Int] = Dictionary(
            uniqueKeysWithValues: VerificationCategory.allCases.map { category in
                (category.rawValue, count(for: category))
            }
        )
        let snapshotResults = results
        let activeImages = indexStats?.totalActiveImages ?? 0
        let activeVideos = indexStats?.totalActiveVideos ?? 0
        let excludedCount = indexStats?.excludedTrashedOrOffline ?? 0
        let dateTag = VerificationUtils.albumDateString()

        Task.detached(priority: .utility) { [weak self] in
            let report = VerificationReport(
                generatedAt: Date(),
                serverURL: serverURL,
                scanMode: entireLibrary ? "entireLibrary" : "snapshotDelta",
                totalScanned: snapshotResults.count,
                immichActiveImages: activeImages,
                immichActiveVideos: activeVideos,
                immichExcludedTrashedOrOffline: excludedCount,
                summary: summaryDict,
                results: snapshotResults
            )

            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

            guard let data = try? encoder.encode(report) else { return }
            let file = JSONReportFile(
                filename: "ImmichPhotoVerifier_\(dateTag).json",
                data: data
            )

            await MainActor.run { [weak self] in
                guard let self, self.reportGeneration == gen else { return }
                self.reportFile = file
            }
        }
    }

    // MARK: - Step 4: Safe Actions (NEVER automatic)

    func uploadMissingMatchesToImmich() {
        guard !isScanning, !isPerformingPhotoAction else { return }
        let items = results(for: .missingOrIncomplete)
        guard !items.isEmpty else { return }
        startUploadTask(items: items, label: "누락 의심")
    }

    func uploadMetadataMatchesToImmich(ids: Set<String>) {
        guard !isScanning, !isPerformingPhotoAction else { return }
        let items = results(for: .metadataMatch).filter { ids.contains($0.localIdentifier) }
        guard !items.isEmpty else { return }
        startUploadTask(items: items, label: "메타데이터 일치")
    }

    func cancelUpload() {
        uploadTask?.cancel()
    }

    private func startUploadTask(items: [VerifiedAssetResult], label: String) {
        isPerformingPhotoAction = true
        uploadProgressText = "업로드 대상 준비 중..."
        UIApplication.shared.isIdleTimerDisabled = true

        uploadTask = Task { [weak self] in
            guard let self else { return }
            await self.performImmichUpload(items: items, label: label)
        }
    }

    private func performImmichUpload(items: [VerifiedAssetResult], label: String) async {
        defer {
            uploadTask = nil
            uploadProgressText = nil
            isPerformingPhotoAction = false
            UIApplication.shared.isIdleTimerDisabled = isScanning
        }

        saveSettings()
        actionMessage = nil
        actionError = nil

        let trimmedURL = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let normalizedURL = VerificationUtils.normalizedServerURL(from: trimmedURL) else {
            actionError = "유효한 Immich 서버 URL을 설정 탭에서 입력하세요."
            return
        }
        guard !trimmedKey.isEmpty else {
            actionError = "Immich API Key를 설정 탭에서 입력하세요."
            return
        }

        let client: ImmichClient
        if let existing = activeClient,
           existing.baseURL == normalizedURL,
           activeClientAPIKey == trimmedKey {
            client = existing
        } else {
            do {
                client = try ImmichClient(serverURL: trimmedURL, apiKey: trimmedKey)
                activeClient = client
                activeClientAPIKey = trimmedKey
            } catch {
                actionError = error.localizedDescription
                return
            }
        }

        let ids = items.map(\.localIdentifier)
        let assetMap = await Task.detached(priority: .userInitiated) {
            PhotoHasher.cleanupOrphanedUploadTempFiles()
            return Self.fetchAssetBoxes(withLocalIdentifiers: ids)
        }.value

        var createdCount = 0
        var duplicateCount = 0
        var failedCount = 0
        var firstError: String?
        var wasCancelled = false

        for (index, item) in items.enumerated() {
            if Task.isCancelled {
                wasCancelled = true
                break
            }

            uploadProgressText = "원본 업로드 중 (\(index + 1)/\(items.count)): \(item.filename)"

            guard let box = assetMap[item.localIdentifier] else {
                failedCount += 1
                if firstError == nil {
                    firstError = "\(item.filename): 사진 보관함에서 항목을 찾을 수 없습니다."
                }
                continue
            }

            do {
                let detached = Task.detached(priority: .userInitiated) {
                    try await PhotoHasher.uploadOriginalAsset(
                        box,
                        primarySHA1: item.primarySHA1,
                        to: client
                    )
                }
                let result = try await withTaskCancellationHandler {
                    try await detached.value
                } onCancel: {
                    detached.cancel()
                }
                if result.isDuplicate {
                    duplicateCount += 1
                } else {
                    createdCount += 1
                }
            } catch is CancellationError {
                wasCancelled = true
                break
            } catch let error as ImmichClientError {
                failedCount += 1
                let detail = "\(item.filename): \(error.localizedDescription)"
                if firstError == nil {
                    firstError = detail
                }
                if case .httpError(let statusCode, _) = error,
                   statusCode == 401 || statusCode == 403 {
                    break
                }
            } catch {
                failedCount += 1
                if firstError == nil {
                    firstError = "\(item.filename): \(error.localizedDescription)"
                }
            }
        }

        if wasCancelled {
            actionMessage = "업로드가 중단되었습니다. (신규 \(createdCount)건, 중복 \(duplicateCount)건)"
        } else if createdCount > 0 || duplicateCount > 0 {
            let failedSuffix = failedCount > 0 ? ", 실패 \(failedCount)건" : ""
            let trashHint = (label == "누락 의심" && duplicateCount > 0)
                ? " (참고: 중복 응답 항목이 재검증에서도 누락으로 보이면 Immich 휴지통/오프라인 상태를 확인하세요.)"
                : ""
            actionMessage = "\(label) 원본 Immich 업로드 완료: 신규 \(createdCount)건, 중복 \(duplicateCount)건\(failedSuffix). 검증 탭에서 재검증하면 '완전 일치'로 확인할 수 있습니다.\(trashHint)"
        }
        if let firstError {
            if failedCount > 1 {
                actionError = "업로드 실패 \(failedCount)건 (첫 오류: \(firstError))"
            } else {
                actionError = "업로드 오류: \(firstError)"
            }
        }
    }

    nonisolated private static func fetchAssetBoxes(withLocalIdentifiers identifiers: [String]) -> [String: AssetBox] {
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: nil)
        var map: [String: AssetBox] = [:]
        map.reserveCapacity(fetched.count)
        fetched.enumerateObjects { asset, _, _ in
            map[asset.localIdentifier] = AssetBox(asset)
        }
        return map
    }

    func createMissingAlbum() async {
        guard !isScanning, !isPerformingPhotoAction else { return }
        let missingIDs = results(for: .missingOrIncomplete).map(\.localIdentifier)
        guard !missingIDs.isEmpty else { return }

        actionMessage = nil
        actionError = nil
        isPerformingPhotoAction = true
        defer { isPerformingPhotoAction = false }

        let albumTitle = "Immich_누락의심_\(VerificationUtils.albumDateString())"

        do {
            let addedCount = try await Self.addAssetsToAlbum(identifiers: missingIDs, albumTitle: albumTitle)
            actionMessage = "'\(albumTitle)' 앨범에 누락 의심 항목 \(addedCount)건을 추가했습니다."
        } catch {
            actionError = "앨범 생성/추가 실패: \(error.localizedDescription)"
        }
    }

    func deleteExactMatches() async {
        guard !isScanning, !isPerformingPhotoAction else { return }
        let targetIDs = Set(results(for: .exactMatch).map(\.localIdentifier))
        guard !targetIDs.isEmpty else { return }
        await performDelete(identifiers: targetIDs, label: "완전 일치")
    }

    func deleteMetadataMatches(ids: Set<String>) async {
        guard !isScanning, !isPerformingPhotoAction else { return }
        let validIDs = ids.intersection(Set(results(for: .metadataMatch).map(\.localIdentifier)))
        guard !validIDs.isEmpty else { return }
        await performDelete(identifiers: validIDs, label: "메타데이터 일치")
    }

    private func performDelete(identifiers: Set<String>, label: String) async {
        guard !isScanning, !isPerformingPhotoAction else { return }
        actionMessage = nil
        actionError = nil
        isPerformingPhotoAction = true
        defer { isPerformingPhotoAction = false }

        do {
            let deletedCount = try await Self.deleteAssetsFromLibrary(identifiers: Array(identifiers))
            removeResults(withIDs: identifiers)
            selectedMetadataIDs.subtract(identifiers)
            rebuildReport(
                serverURL: lastScanServerURL.isEmpty
                    ? serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
                    : lastScanServerURL,
                entireLibrary: lastScanEntireLibrary,
                indexStats: lastIndexSummary
            )
            refreshLibraryCounts()
            actionMessage = "\(label) 항목 \(deletedCount)건을 iOS 최근 삭제된 항목(휴지통)으로 이동했습니다."
        } catch {
            actionError = "삭제가 취소되었거나 실패했습니다: \(error.localizedDescription)"
        }
    }

    nonisolated private static func addAssetsToAlbum(
        identifiers: [String],
        albumTitle: String
    ) async throws -> Int {
        let countBox = IntBox()
        let errorBox = ErrorBox()

        try await PHPhotoLibrary.shared().performChanges {
            let assets = PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: nil)
            guard assets.count > 0 else {
                countBox.set(0)
                return
            }

            let fetchOptions = PHFetchOptions()
            fetchOptions.predicate = NSPredicate(format: "title = %@", albumTitle)
            let existing = PHAssetCollection.fetchAssetCollections(
                with: .album,
                subtype: .albumRegular,
                options: fetchOptions
            )

            var writableAlbum: PHAssetCollection?
            existing.enumerateObjects { collection, _, stop in
                if collection.canPerform(.addContent) {
                    writableAlbum = collection
                    stop.pointee = true
                }
            }

            let collectionRequest: PHAssetCollectionChangeRequest?
            if let writableAlbum {
                collectionRequest = PHAssetCollectionChangeRequest(for: writableAlbum)
            } else {
                collectionRequest = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: albumTitle)
            }

            guard let collectionRequest else {
                errorBox.set(PhotoActionError.albumRequestFailed(albumTitle))
                return
            }

            collectionRequest.addAssets(assets)
            countBox.set(assets.count)
        }

        if let error = errorBox.get() {
            throw error
        }
        return countBox.get()
    }

    nonisolated private static func deleteAssetsFromLibrary(identifiers: [String]) async throws -> Int {
        let countBox = IntBox()
        try await PHPhotoLibrary.shared().performChanges {
            let assets = PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: nil)
            countBox.set(assets.count)
            guard assets.count > 0 else { return }
            PHAssetChangeRequest.deleteAssets(assets)
        }
        return countBox.get()
    }
}
