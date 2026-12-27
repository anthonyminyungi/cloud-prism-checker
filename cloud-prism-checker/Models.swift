import Foundation
import Security
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Normalization & Formatting Utilities

nonisolated enum VerificationUtils {
    /// Normalizes an Immich checksum (Base64 20-byte SHA-1 or 40-char hex) into lowercase 40-char hex.
    static func normalizeChecksumToHex(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Already a 40-char hex digest?
        if trimmed.count == 40, trimmed.allSatisfy({ $0.isHexDigit }) {
            return trimmed.lowercased()
        }

        // Convert URL-safe Base64 to standard Base64 and pad to a multiple of 4.
        var base64 = trimmed
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder != 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }

        guard let data = Data(base64Encoded: base64), data.count == 20 else {
            return nil
        }
        return hexString(from: data)
    }

    private static let hexBytes: [UInt8] = Array("0123456789abcdef".utf8)

    static func hexString(from data: Data) -> String {
        var bytes = [UInt8]()
        bytes.reserveCapacity(data.count * 2)
        for byte in data {
            bytes.append(hexBytes[Int(byte >> 4)])
            bytes.append(hexBytes[Int(byte & 0x0F)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static let duplicateParenRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: #"\s*\(\d+\)$"#)
    }()

    private static let duplicateCopyRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: #"\s+copy(\s+\d+)?$"#)
    }()

    private nonisolated final class FallbackDateFormatters: @unchecked Sendable {
        let lock = NSLock()
        let isoFractional: ISO8601DateFormatter = {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter
        }()
        let isoStandard: ISO8601DateFormatter = {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime]
            return formatter
        }()
    }

    private nonisolated final class CachedUIFormatters: @unchecked Sendable {
        let lock = NSLock()
        let byteCount: ByteCountFormatter = {
            let formatter = ByteCountFormatter()
            formatter.countStyle = .file
            formatter.allowedUnits = [.useBytes, .useKB, .useMB, .useGB, .useTB]
            return formatter
        }()
        let albumDate: DateFormatter = {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyyMMdd"
            return formatter
        }()
        let displayDate: DateFormatter = {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "ko_KR")
            formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
            return formatter
        }()
    }

    private static let uiFormatters = CachedUIFormatters()
    private static let fallbackDateFormatters = FallbackDateFormatters()

    /// Strips path prefix and extension, lowercases, normalizes Unicode NFC (when non-ASCII), removes duplicate suffixes like "(1)" or "copy", and drops whitespace.
    static func normalizeFilenameStem(_ filename: String?) -> String {
        guard let filename else { return "" }
        let trimmed = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        // Use last path component if a path with slashes is passed.
        let baseName: Substring
        if let lastSlash = trimmed.lastIndex(of: "/"), lastSlash < trimmed.index(before: trimmed.endIndex) {
            baseName = trimmed[trimmed.index(after: lastSlash)...]
        } else {
            baseName = trimmed[...]
        }

        // Remove last path extension without bridging to NSString on every item.
        let withoutExtension: String
        if let lastDot = baseName.lastIndex(of: "."), lastDot != baseName.startIndex {
            let prefix = baseName[..<lastDot]
            withoutExtension = prefix.isEmpty ? String(baseName) : String(prefix)
        } else {
            withoutExtension = String(baseName)
        }

        // ASCII fast path avoids Unicode NFC normalization cost for typical camera filenames.
        let normalized = withoutExtension.utf8.allSatisfy({ $0 < 128 })
            ? withoutExtension
            : withoutExtension.precomposedStringWithCanonicalMapping

        var stem = normalized.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stem.isEmpty else { return "" }

        var changed = true
        while changed {
            changed = false
            // cloud-prism: strip trailing "+<digits>" duplicate suffix (e.g. IMG_1234+1)
            if let plusIdx = stem.lastIndex(of: "+"), plusIdx > stem.startIndex {
                let digits = stem[stem.index(after: plusIdx)...]
                if !digits.isEmpty && digits.allSatisfy({ $0.isASCII && $0.isNumber }) {
                    stem = String(stem[..<plusIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
                    changed = true
                    continue
                }
            }
            if stem.hasSuffix(")") {
                let nsRange = NSRange(stem.startIndex..<stem.endIndex, in: stem)
                if let match = duplicateParenRegex.firstMatch(in: stem, range: nsRange),
                   let swiftRange = Range(match.range, in: stem) {
                    stem.removeSubrange(swiftRange)
                    stem = stem.trimmingCharacters(in: .whitespacesAndNewlines)
                    changed = true
                    continue
                }
            }
            if stem.contains("copy") {
                let nsRange = NSRange(stem.startIndex..<stem.endIndex, in: stem)
                if let match = duplicateCopyRegex.firstMatch(in: stem, range: nsRange),
                   let swiftRange = Range(match.range, in: stem) {
                    stem.removeSubrange(swiftRange)
                    stem = stem.trimmingCharacters(in: .whitespacesAndNewlines)
                    changed = true
                }
            }
        }

        if stem.contains(where: \.isWhitespace) {
            return stem.filter { !$0.isWhitespace }
        }
        return stem
    }

    /// Zero-allocation UTF-8 ISO-8601 / EXIF timestamp parser with locked formatter fallback.
    static func parseImmichDate(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let fast = parseCivilTimestampUTF8(trimmed) {
            return fast
        }

        let store = fallbackDateFormatters
        store.lock.lock()
        defer { store.lock.unlock() }
        if let date = store.isoFractional.date(from: trimmed) {
            return date
        }
        return store.isoStandard.date(from: trimmed)
    }

    private static func parseCivilTimestampUTF8(_ s: String) -> Date? {
        let bytes = Array(s.utf8)
        let n = bytes.count
        // Minimum length: "YYYY-MM-DD HH:MM:SS" (19 bytes)
        guard n >= 19 else { return nil }

        @inline(__always)
        func parseDigits(_ start: Int, _ count: Int) -> Int? {
            guard start + count <= n else { return nil }
            var value = 0
            for i in start..<(start + count) {
                let b = bytes[i]
                guard b >= 48 && b <= 57 else { return nil }
                value = value * 10 + Int(b - 48)
            }
            return value
        }

        let sep1 = bytes[4]
        let sep2 = bytes[7]
        guard (sep1 == 45 && sep2 == 45) || (sep1 == 58 && sep2 == 58) else { return nil } // '-' or ':'
        let dateTimeSep = bytes[10]
        guard dateTimeSep == 84 || dateTimeSep == 116 || dateTimeSep == 32 else { return nil } // 'T', 't', ' '
        guard bytes[13] == 58 && bytes[16] == 58 else { return nil } // ':'

        guard let year = parseDigits(0, 4),
              let month = parseDigits(5, 2),
              let day = parseDigits(8, 2),
              let hour = parseDigits(11, 2),
              let minute = parseDigits(14, 2),
              let second = parseDigits(17, 2) else {
            return nil
        }

        guard (1...12).contains(month),
              day >= 1 && day <= daysInMonth(year: year, month: month),
              (0...23).contains(hour),
              (0...59).contains(minute),
              (0...60).contains(second) else {
            return nil
        }

        var idx = 19
        var fractionalSeconds: Double = 0

        // Optional fractional seconds: ".123", ".123456", etc.
        if idx < n && bytes[idx] == 46 { // '.'
            idx += 1
            let fracStart = idx
            var scale = 0.1
            var digitsSeen = 0
            while idx < n && bytes[idx] >= 48 && bytes[idx] <= 57 {
                if digitsSeen < 9 {
                    fractionalSeconds += Double(bytes[idx] - 48) * scale
                    scale *= 0.1
                }
                digitsSeen += 1
                idx += 1
            }
            guard idx > fracStart else { return nil }
        }

        var tzOffsetSeconds = 0
        if idx < n {
            let tz = bytes[idx]
            if tz == 90 || tz == 122 { // 'Z' or 'z'
                idx += 1
            } else if tz == 43 || tz == 45 { // '+' or '-'
                let sign = (tz == 43) ? 1 : -1
                idx += 1
                guard let tzHour = parseDigits(idx, 2), (0...23).contains(tzHour) else { return nil }
                idx += 2
                var tzMin = 0
                if idx < n {
                    if bytes[idx] == 58 { // ':'
                        idx += 1
                        guard let parsedMin = parseDigits(idx, 2), (0...59).contains(parsedMin) else { return nil }
                        tzMin = parsedMin
                        idx += 2
                    } else if idx + 2 <= n && bytes[idx] >= 48 && bytes[idx] <= 57 {
                        guard let parsedMin = parseDigits(idx, 2), (0...59).contains(parsedMin) else { return nil }
                        tzMin = parsedMin
                        idx += 2
                    }
                }
                tzOffsetSeconds = sign * (tzHour * 3600 + tzMin * 60)
            } else {
                return nil
            }
        }

        guard idx == n else { return nil }

        // Howard Hinnant's civil-from-days inverse (exact Gregorian calendar to Unix epoch days).
        let adjY = month <= 2 ? year - 1 : year
        let era = (adjY >= 0 ? adjY : adjY - 399) / 400
        let yoe = adjY - era * 400
        let adjM = month + (month > 2 ? -3 : 9)
        let doy = (153 * adjM + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let daysSinceEpoch = era * 146097 + doe - 719468

        let epochSeconds = Double(daysSinceEpoch) * 86400.0
            + Double(hour * 3600 + minute * 60 + second - tzOffsetSeconds)
            + fractionalSeconds
        return Date(timeIntervalSince1970: epochSeconds)
    }

    private static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12:
            return 31
        case 4, 6, 9, 11:
            return 30
        case 2:
            let isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
            return isLeap ? 29 : 28
        default:
            return 0
        }
    }

    static func captureBucket(for date: Date) -> Int64 {
        Int64(floor(date.timeIntervalSince1970 / 10.0))
    }

    static func formatBytes(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "0 B" }
        let store = uiFormatters
        store.lock.lock()
        defer { store.lock.unlock() }
        return store.byteCount.string(fromByteCount: bytes)
    }

    static func albumDateString(from date: Date = Date()) -> String {
        let store = uiFormatters
        store.lock.lock()
        defer { store.lock.unlock() }
        return store.albumDate.string(from: date)
    }

    static func displayDateString(_ date: Date?) -> String {
        guard let date else { return "촬영일 없음" }
        let store = uiFormatters
        store.lock.lock()
        defer { store.lock.unlock() }
        return store.displayDate.string(from: date)
    }

    static func normalizedServerURL(from raw: String) -> URL? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        if trimmed.lowercased().hasSuffix("/api") {
            trimmed.removeLast(4)
            while trimmed.hasSuffix("/") {
                trimmed.removeLast()
            }
        }
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty else {
            return nil
        }
        return components.url
    }
}

// MARK: - Immich Index Models

nonisolated enum ImmichMediaType: String, Codable, Sendable {
    case image = "IMAGE"
    case video = "VIDEO"
}

nonisolated struct ImmichAssetSummary: Codable, Sendable, Hashable, Identifiable {
    let id: String
    let type: String
    let checksumHex: String?
    let originalFileName: String
    let normalizedStem: String
    let captureDate: Date?
    let fileSizeInBytes: Int64?
    let width: Int?
    let height: Int?
    let durationSeconds: Double?
    let livePhotoVideoId: String?
    let isArchived: Bool

    init(
        id: String,
        type: String,
        checksumHex: String?,
        originalFileName: String,
        normalizedStem: String,
        captureDate: Date?,
        fileSizeInBytes: Int64?,
        width: Int?,
        height: Int?,
        durationSeconds: Double? = nil,
        livePhotoVideoId: String?,
        isArchived: Bool
    ) {
        self.id = id
        self.type = type
        self.checksumHex = checksumHex
        self.originalFileName = originalFileName
        self.normalizedStem = normalizedStem
        self.captureDate = captureDate
        self.fileSizeInBytes = fileSizeInBytes
        self.width = width
        self.height = height
        self.durationSeconds = durationSeconds
        self.livePhotoVideoId = livePhotoVideoId
        self.isArchived = isArchived
    }

    var resolutionText: String {
        if let width, let height, width > 0, height > 0 {
            return "\(width)×\(height)"
        }
        return "해상도 미상"
    }
}

nonisolated struct ImmichIndexStats: Sendable {
    let totalActiveImages: Int
    let totalActiveVideos: Int
    let excludedTrashedOrOffline: Int
    let archiveQuerySupported: Bool
    let warnings: [String]
}

nonisolated struct ImmichActiveIndex: Sendable {
    let byChecksumHex: [String: [ImmichAssetSummary]]
    let byId: [String: ImmichAssetSummary]
    let byStem: [String: [ImmichAssetSummary]]
    let byCaptureBucket: [Int64: [ImmichAssetSummary]]
    let totalActiveImages: Int
    let totalActiveVideos: Int
    let excludedTrashedOrOffline: Int
    let archiveQuerySupported: Bool
    let warnings: [String]

    var stats: ImmichIndexStats {
        ImmichIndexStats(
            totalActiveImages: totalActiveImages,
            totalActiveVideos: totalActiveVideos,
            excludedTrashedOrOffline: excludedTrashedOrOffline,
            archiveQuerySupported: archiveQuerySupported,
            warnings: warnings
        )
    }
}

nonisolated struct IndexBuildProgress: Sendable {
    let phaseLabel: String
    let scannedImages: Int
    let scannedVideos: Int
    let excludedCount: Int
    let expectedTotal: Int?
    let currentPage: Int
    let lastPageDurationMs: Int
    let elapsedSeconds: Int
}

// MARK: - Snapshot & Keychain Persistence

nonisolated struct BaselineSnapshot: Codable, Sendable {
    let createdAt: Date
    let assetIdentifiers: Set<String>
}

nonisolated enum SnapshotStore {
    private static let fileName = "baseline_snapshot.json"

    static var fileURL: URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return documents.appendingPathComponent(fileName)
    }

    static func load() -> BaselineSnapshot? {
        let url = fileURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        do {
            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(BaselineSnapshot.self, from: data)
        } catch {
            return nil
        }
    }

    static func save(_ snapshot: BaselineSnapshot) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(snapshot)
        try data.write(to: fileURL, options: [.atomic])
    }

    static func delete() throws {
        let url = fileURL
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }
}

nonisolated enum KeychainHelper {
    private static let service = "com.local.ImmichPhotoVerifier"
    private static let account = "immich_api_key"

    enum KeychainError: LocalizedError, Sendable {
        case unexpectedStatus(OSStatus)

        var errorDescription: String? {
            switch self {
            case .unexpectedStatus(let status):
                return "Keychain 오류 (코드: \(status))"
            }
        }
    }

    static func save(apiKey: String) throws {
        let encoded = Data(apiKey.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]

        let attributes: [String: Any] = [
            kSecValueData as String: encoded
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus == errSecItemNotFound {
            var newItem = query
            newItem[kSecValueData as String] = encoded
            newItem[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            let addStatus = SecItemAdd(newItem as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw KeychainError.unexpectedStatus(addStatus)
            }
            return
        }
        throw KeychainError.unexpectedStatus(updateStatus)
    }

    static func load() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let value = String(data: data, encoding: .utf8) else {
            return nil
        }
        return value
    }

    static func delete() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

// MARK: - Verification Result & Export Report

nonisolated enum LocalMediaKind: String, Codable, Sendable {
    case photo
    case video
    case livePhoto

    var title: String {
        switch self {
        case .photo: return "사진"
        case .video: return "동영상"
        case .livePhoto: return "라이브포토"
        }
    }

    var systemImage: String {
        switch self {
        case .photo: return "photo"
        case .video: return "video"
        case .livePhoto: return "livephoto"
        }
    }
}

nonisolated enum VerificationCategory: String, Codable, Sendable, CaseIterable, Identifiable {
    case exactMatch
    case metadataMatch
    case missingOrIncomplete
    case readError

    var id: String { rawValue }

    var shortTitle: String {
        switch self {
        case .exactMatch: return "완전 일치"
        case .metadataMatch: return "메타 일치"
        case .missingOrIncomplete: return "누락 의심"
        case .readError: return "읽기 실패"
        }
    }

    var fullTitle: String {
        switch self {
        case .exactMatch: return "완전 일치 · 삭제 안전"
        case .metadataMatch: return "원본 교체/포맷 변환 추정"
        case .missingOrIncomplete: return "Immich 누락 의심 · 삭제 금지"
        case .readError: return "읽기 실패/보류 · 삭제 금지"
        }
    }

    var systemImage: String {
        switch self {
        case .exactMatch: return "checkmark.seal.fill"
        case .metadataMatch: return "exclamationmark.triangle.fill"
        case .missingOrIncomplete: return "xmark.octagon.fill"
        case .readError: return "icloud.slash.fill"
        }
    }

    var tintColor: Color {
        switch self {
        case .exactMatch: return .green
        case .metadataMatch: return .orange
        case .missingOrIncomplete: return .red
        case .readError: return .gray
        }
    }
}

nonisolated struct VerifiedAssetResult: Codable, Sendable, Identifiable, Hashable {
    let id: String
    let localIdentifier: String
    let filename: String
    let creationDate: Date?
    let mediaKind: LocalMediaKind
    let pixelWidth: Int
    let pixelHeight: Int
    let byteSize: Int64
    let primarySHA1: String?
    let pairedVideoSHA1: String?
    let editedSHA1: String?
    let hasEditedVersion: Bool
    let category: VerificationCategory
    let livePhotoVideoMissing: Bool
    let reason: String
    let matchedImmichAsset: ImmichAssetSummary?
    let matchedLivePhotoVideoId: String?
    let errorMessage: String?
    let matchedViaRenderedVersion: Bool
    let visualSimilarityPercent: Double?
    let dhashDistance: Int?
    let visualVerifiedSafe: Bool
    let guardWarnings: [String]

    init(
        id: String,
        localIdentifier: String,
        filename: String,
        creationDate: Date?,
        mediaKind: LocalMediaKind,
        pixelWidth: Int,
        pixelHeight: Int,
        byteSize: Int64,
        primarySHA1: String?,
        pairedVideoSHA1: String?,
        editedSHA1: String?,
        hasEditedVersion: Bool,
        category: VerificationCategory,
        livePhotoVideoMissing: Bool,
        reason: String,
        matchedImmichAsset: ImmichAssetSummary?,
        matchedLivePhotoVideoId: String?,
        errorMessage: String?,
        matchedViaRenderedVersion: Bool = false,
        visualSimilarityPercent: Double? = nil,
        dhashDistance: Int? = nil,
        visualVerifiedSafe: Bool = false,
        guardWarnings: [String] = []
    ) {
        self.id = id
        self.localIdentifier = localIdentifier
        self.filename = filename
        self.creationDate = creationDate
        self.mediaKind = mediaKind
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.byteSize = byteSize
        self.primarySHA1 = primarySHA1
        self.pairedVideoSHA1 = pairedVideoSHA1
        self.editedSHA1 = editedSHA1
        self.hasEditedVersion = hasEditedVersion
        self.category = category
        self.livePhotoVideoMissing = livePhotoVideoMissing
        self.reason = reason
        self.matchedImmichAsset = matchedImmichAsset
        self.matchedLivePhotoVideoId = matchedLivePhotoVideoId
        self.errorMessage = errorMessage
        self.matchedViaRenderedVersion = matchedViaRenderedVersion
        self.visualSimilarityPercent = visualSimilarityPercent
        self.dhashDistance = dhashDistance
        self.visualVerifiedSafe = visualVerifiedSafe
        self.guardWarnings = guardWarnings
    }

    var localResolutionText: String {
        if pixelWidth > 0 && pixelHeight > 0 {
            return "\(pixelWidth)×\(pixelHeight)"
        }
        return "해상도 미상"
    }
}

nonisolated struct VerificationReport: Codable, Sendable {
    let generatedAt: Date
    let serverURL: String
    let scanMode: String
    let totalScanned: Int
    let immichActiveImages: Int
    let immichActiveVideos: Int
    let immichExcludedTrashedOrOffline: Int
    let summary: [String: Int]
    let results: [VerifiedAssetResult]
}

nonisolated struct JSONReportFile: Transferable, Sendable {
    let filename: String
    let data: Data

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .json) { file in
            file.data
        }
        .suggestedFileName { file in
            file.filename
        }
    }
}
