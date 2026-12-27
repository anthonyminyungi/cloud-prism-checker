import CoreGraphics
import Foundation
import ImageIO
import UIKit

// MARK: - Perceptual Signature Models (ported from cloud-prism/src/visual.rs)

nonisolated struct ImageSignature: Sendable {
    let dhash: UInt64
    let dhashEdgeMask: UInt64
    let rgbNorm: [Float]
    let rgbValid: Bool
    let rgbRaw: [Float]
    let lumaPatch: [UInt8]
    let patchW: Int
    let patchH: Int
    let lumaMean: Float
    let aspectRatio: Double
}

nonisolated struct VisualSimilarity: Sendable {
    let dhashDistance: Int
    let rgbCorrelation: Float
    let colorMAE: Float
    let chromaMAE: Float
    let maxPatchChromaMAE: Float
    let maxPatchMAE: Float
    let p98LumaDiff: Float
    let aspectRatioDiff: Double
    let lowVarianceWarning: Bool

    var displaySimilarityPercent: Double {
        Double(min(max(rgbCorrelation, 0), 1)) * 100.0
    }
}

// MARK: - cloud-prism Verification Thresholds & Guards

nonisolated enum VisualVerifier {
    // Image SafeDuplicate thresholds (cloud-prism/src/visual.rs)
    static let safeMaxDHashDistance = 3
    static let dhashMinActiveBits = 8
    static let safeMinRGBCorrelation: Float = 0.985
    static let safeMaxColorMAE: Float = 0.035
    static let safeMaxChromaMAE: Float = 0.04
    static let safeMaxPatchChromaMAE: Float = 0.14
    static let safeMaxPatchMAE: Float = 0.035
    static let safeMaxP98LumaDiff: Float = 0.09
    static let safeMaxAspectRatioDiff: Double = 0.05
    static let minRGBStdDev: Double = 0.015

    // Review band (outside this band -> visual NoMatch, preventing burst false positives)
    static let reviewMaxDHashDistance = 14
    static let reviewMinRGBCorrelation: Float = 0.85

    // Video thresholds
    static let videoSafeMaxDHashDistance = 10
    static let videoSafeMinRGBCorrelation: Float = 0.90
    static let videoSafeMaxChromaMAE: Float = 0.10
    static let videoMaxDurationAbsDiffSecs = 2.0
    static let videoMaxDurationRelDiff = 0.05
    static let videoStrictRoundingSecs = 0.25

    // Quality regression ratios (cloud-prism/src/trash_audit.rs)
    static let resolutionDowngradeRatio = 1.15
    static let videoDurationDowngradeAbsSecs = 1.0
    static let videoDurationDowngradeRel = 0.01
    static let videoFileSizeDowngradeRatio = 1.5

    // Burst / sequence guards
    static let burstMinCaptureDiffMs: Int64 = 2_000
    static let burstMinMsTimestampDiff: Int64 = 100
    static let burstMaxCaptureDiffMs: Int64 = 600_000
    static let burstMaxFilenameSeqDelta: UInt64 = 20

    // Aspect-adaptive luma patch geometry
    private static let patchLumaSize = 128
    private static let patchBlockSize = 8
    private static let tallAspectThreshold = 0.65
    private static let wideAspectThreshold = 1.54

    // MARK: - Signature Decoding

    static func decodeImageSignature(from data: Data) -> ImageSignature? {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }

        var orientation: CGImagePropertyOrientation = .up
        if let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let raw = properties[kCGImagePropertyOrientation] as? UInt32,
           let parsed = CGImagePropertyOrientation(rawValue: raw) {
            orientation = parsed
        }
        return decodeImageSignature(from: cgImage, orientation: orientation)
    }

    static func decodeImageSignature(from image: UIImage) -> ImageSignature? {
        guard let cgImage = image.cgImage else { return nil }
        let orientation = cgOrientation(from: image.imageOrientation)
        return decodeImageSignature(from: cgImage, orientation: orientation)
    }

    private static func decodeImageSignature(
        from cgImage: CGImage,
        orientation: CGImagePropertyOrientation
    ) -> ImageSignature? {
        let orientedSize = orientedPixelSize(width: cgImage.width, height: cgImage.height, orientation: orientation)
        guard orientedSize.width > 0, orientedSize.height > 0 else { return nil }
        let aspectRatio = Double(orientedSize.width) / Double(orientedSize.height)

        // 1. 9x8 grayscale for 64-bit dHash + edge mask (ignores <= 2 luma flat noise)
        guard let gray9x8 = renderGrayscaleBytes(cgImage: cgImage, orientation: orientation, width: 9, height: 8) else {
            return nil
        }
        var dhash: UInt64 = 0
        var dhashEdgeMask: UInt64 = 0
        for y in 0..<8 {
            let row = y * 9
            for x in 0..<8 {
                let bit = UInt64(1) << UInt64(y * 8 + x)
                let left = gray9x8[row + x]
                let right = gray9x8[row + x + 1]
                if left < right {
                    dhash |= bit
                }
                if abs(Int(left) - Int(right)) > 2 {
                    dhashEdgeMask |= bit
                }
            }
        }

        // 2. 16x16 RGB (768-dim raw + zero-mean unit-norm vector)
        guard let rgba16 = renderRGBABytes(cgImage: cgImage, orientation: orientation, width: 16, height: 16) else {
            return nil
        }
        var rgbRaw = [Float]()
        rgbRaw.reserveCapacity(16 * 16 * 3)
        var sum = 0.0
        for i in 0..<(16 * 16) {
            let base = i * 4
            let r = Float(rgba16[base]) / 255.0
            let g = Float(rgba16[base + 1]) / 255.0
            let b = Float(rgba16[base + 2]) / 255.0
            rgbRaw.append(r)
            rgbRaw.append(g)
            rgbRaw.append(b)
            sum += Double(r) + Double(g) + Double(b)
        }

        let mean = Float(sum / Double(rgbRaw.count))
        var centered = [Float]()
        centered.reserveCapacity(rgbRaw.count)
        var sqSum = 0.0
        for v in rgbRaw {
            let c = v - mean
            centered.append(c)
            sqSum += Double(c) * Double(c)
        }

        let norm = sqSum.squareRoot()
        let stdDev = (sqSum / Double(max(rgbRaw.count, 1))).squareRoot()
        let rgbValid = norm >= 1e-6 && norm.isFinite && stdDev.isFinite && stdDev >= minRGBStdDev
        let rgbNorm: [Float]
        if rgbValid {
            let inv = Float(1.0 / norm)
            rgbNorm = centered.map { $0 * inv }
        } else {
            rgbNorm = Array(repeating: 0, count: rgbRaw.count)
        }

        // 3. Aspect-adaptive grayscale buffer for strict 8x8 patch & p98 luma diffing
        let (patchW, patchH) = selectPatchDimensions(aspectRatio: aspectRatio)
        guard let lumaPatch = renderGrayscaleBytes(cgImage: cgImage, orientation: orientation, width: patchW, height: patchH) else {
            return nil
        }
        var lumaSum: UInt64 = 0
        for v in lumaPatch { lumaSum += UInt64(v) }
        let lumaMean = Float(Double(lumaSum) / (Double(max(lumaPatch.count, 1)) * 255.0))

        return ImageSignature(
            dhash: dhash,
            dhashEdgeMask: dhashEdgeMask,
            rgbNorm: rgbNorm,
            rgbValid: rgbValid,
            rgbRaw: rgbRaw,
            lumaPatch: lumaPatch,
            patchW: patchW,
            patchH: patchH,
            lumaMean: lumaMean,
            aspectRatio: aspectRatio
        )
    }

    // MARK: - Signature Comparison

    static func compareSignatures(_ a: ImageSignature, _ b: ImageSignature) -> VisualSimilarity {
        let activeMask = a.dhashEdgeMask | b.dhashEdgeMask
        let dhashDistance: Int
        if activeMask.nonzeroBitCount >= dhashMinActiveBits {
            dhashDistance = ((a.dhash ^ b.dhash) & activeMask).nonzeroBitCount
        } else {
            dhashDistance = (a.dhash ^ b.dhash).nonzeroBitCount
        }

        let lowVarianceWarning = !a.rgbValid || !b.rgbValid
        let rgbCorrelation: Float
        if a.rgbValid && b.rgbValid && a.rgbNorm.count == b.rgbNorm.count {
            var dot = 0.0
            for i in 0..<a.rgbNorm.count {
                dot += Double(a.rgbNorm[i]) * Double(b.rgbNorm[i])
            }
            rgbCorrelation = dot.isFinite ? min(max(Float(dot), -1.0), 1.0) : 0.0
        } else {
            rgbCorrelation = 0.0
        }

        let pixelCount = min(a.rgbRaw.count, b.rgbRaw.count) / 3
        var colorAbsSum = 0.0
        var chromaAbsSum = 0.0
        for i in 0..<pixelCount {
            let base = i * 3
            let ra = a.rgbRaw[base], ga = a.rgbRaw[base + 1], ba = a.rgbRaw[base + 2]
            let rb = b.rgbRaw[base], gb = b.rgbRaw[base + 1], bb = b.rgbRaw[base + 2]
            colorAbsSum += Double(abs(ra - rb) + abs(ga - gb) + abs(ba - bb))

            let rgDiff = abs((ra - ga) - (rb - gb))
            let gbDiff = abs((ga - ba) - (gb - bb))
            let brDiff = abs((ba - ra) - (bb - rb))
            chromaAbsSum += Double(rgDiff + gbDiff + brDiff)
        }
        let denom = Double(max(pixelCount * 3, 1))
        let colorMAE = min(max(Float(colorAbsSum / denom), 0), 1)
        let chromaMAE = min(max(Float(chromaAbsSum / denom), 0), 1)

        // Localized 4x4 chroma patch diff on 16x16 RGB
        var maxPatchChromaMAE: Float = 0
        if pixelCount == 16 * 16 {
            let blockDenom = Double(4 * 4 * 3)
            for by in 0..<4 {
                for bx in 0..<4 {
                    var blockSum = 0.0
                    for dy in 0..<4 {
                        for dx in 0..<4 {
                            let idx = ((by * 4 + dy) * 16 + (bx * 4 + dx)) * 3
                            let ra = a.rgbRaw[idx], ga = a.rgbRaw[idx + 1], ba = a.rgbRaw[idx + 2]
                            let rb = b.rgbRaw[idx], gb = b.rgbRaw[idx + 1], bb = b.rgbRaw[idx + 2]
                            let rgDiff = abs((ra - ga) - (rb - gb))
                            let gbDiff = abs((ga - ba) - (gb - bb))
                            let brDiff = abs((ba - ra) - (bb - rb))
                            blockSum += Double(rgDiff + gbDiff + brDiff)
                        }
                    }
                    let patchMAE = min(max(Float(blockSum / blockDenom), 0), 1)
                    if patchMAE > maxPatchChromaMAE {
                        maxPatchChromaMAE = patchMAE
                    }
                }
            }
        }

        let (maxPatchMAE, p98LumaDiff) = computePatchMetrics(a, b)
        let maxAR = max(a.aspectRatio, b.aspectRatio, 1e-9)
        let aspectRatioDiff = min(max(abs(a.aspectRatio - b.aspectRatio) / maxAR, 0), 1)

        return VisualSimilarity(
            dhashDistance: dhashDistance,
            rgbCorrelation: rgbCorrelation,
            colorMAE: colorMAE,
            chromaMAE: chromaMAE,
            maxPatchChromaMAE: maxPatchChromaMAE,
            maxPatchMAE: maxPatchMAE,
            p98LumaDiff: p98LumaDiff,
            aspectRatioDiff: aspectRatioDiff,
            lowVarianceWarning: lowVarianceWarning
        )
    }

    // MARK: - Guard Evaluations

    static func collectSecondaryVisualGuardViolations(_ sim: VisualSimilarity) -> [String] {
        var violations: [String] = []
        if sim.aspectRatioDiff > safeMaxAspectRatioDiff {
            violations.append(String(format: "종횡비 차이(%.1f%%) 크롭본 의심", sim.aspectRatioDiff * 100.0))
        }
        if sim.colorMAE > safeMaxColorMAE {
            violations.append(String(format: "밝기·노출 차이(%.3f)", sim.colorMAE))
        }
        if sim.chromaMAE > safeMaxChromaMAE {
            violations.append(String(format: "색상·채도 차이(%.3f)", sim.chromaMAE))
        }
        if sim.maxPatchChromaMAE > safeMaxPatchChromaMAE {
            violations.append(String(format: "국소 색상·마킹 차이(%.2f)", sim.maxPatchChromaMAE))
        }
        if sim.maxPatchMAE > safeMaxPatchMAE {
            violations.append(String(format: "국소 영역 세부 차이(%.1f%%)", sim.maxPatchMAE * 100.0))
        }
        if sim.p98LumaDiff > safeMaxP98LumaDiff {
            violations.append(String(format: "미세 변화(상위2%% %.1f%%)", sim.p98LumaDiff * 100.0))
        }
        return violations
    }

    static func formatQualityTier(_ filename: String) -> Int {
        let lower = filename.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let dot = lower.lastIndex(of: ".") else { return 0 }
        let ext = lower[lower.index(after: dot)...]
        switch ext {
        case "dng", "cr2", "cr3", "nef", "arw", "orf", "rw2", "pef", "raf":
            return 4
        case "heic", "heif", "avif":
            return 3
        case "png", "tif", "tiff", "bmp":
            return 2
        case "jpg", "jpeg", "webp", "gif":
            return 1
        default:
            return 0
        }
    }

    static func checkImageQualityRegression(
        localW: Int,
        localH: Int,
        localFilename: String,
        immichW: Int?,
        immichH: Int?,
        immichFilename: String
    ) -> [String] {
        var warnings: [String] = []
        if formatQualityTier(localFilename) == 4 && formatQualityTier(immichFilename) < 4 {
            warnings.append("화질 역전(iPhone이 RAW 원본, Immich는 일반 포맷)")
        }
        if localW > 0, localH > 0,
           let iw = immichW, let ih = immichH, iw > 0, ih > 0 {
            let localPx = Double(localW) * Double(localH)
            let immichPx = Double(iw) * Double(ih)
            if localPx > immichPx * resolutionDowngradeRatio {
                warnings.append("화질 역전(iPhone 사진이 Immich보다 고해상도)")
            }
        }
        return warnings
    }

    static func checkVideoQualityRegression(
        localW: Int,
        localH: Int,
        localDuration: Double?,
        localSize: Int64,
        immichW: Int?,
        immichH: Int?,
        immichDuration: Double?,
        immichSize: Int64?
    ) -> [String] {
        var warnings: [String] = []
        if localW > 0, localH > 0,
           let iw = immichW, let ih = immichH, iw > 0, ih > 0 {
            let localPx = Double(localW) * Double(localH)
            let immichPx = Double(iw) * Double(ih)
            if localPx > immichPx * resolutionDowngradeRatio {
                warnings.append("화질 역전(iPhone 영상이 Immich보다 고해상도)")
            }
        }
        if let ld = localDuration, let id = immichDuration, ld.isFinite, id.isFinite, ld > 0, id > 0 {
            let absDiff = abs(ld - id)
            let relDiff = absDiff / max(ld, id, 1e-6)
            if ld > id + videoDurationDowngradeAbsSecs && relDiff > videoDurationDowngradeRel {
                warnings.append(String(format: "재생시간 역전(잘림 의심: %.1f초 ↔ %.1f초)", ld, id))
            } else if absDiff > videoStrictRoundingSecs && (absDiff > videoMaxDurationAbsDiffSecs || relDiff > videoMaxDurationRelDiff) {
                warnings.append(String(format: "재생시간 차이(%.1f초 ↔ %.1f초)", ld, id))
            }
        }
        if localSize > 0, let isz = immichSize, isz > 0, Double(localSize) > Double(isz) * videoFileSizeDowngradeRatio {
            let ratio = Double(localSize) / Double(isz)
            warnings.append(String(format: "용량·비트레이트 역전(iPhone이 %.1f배 큼)", ratio))
        }
        return warnings
    }

    static func isSameUniqueAssetStemPair(_ nameA: String, _ nameB: String) -> Bool {
        let stemA = VerificationUtils.normalizeFilenameStem(nameA)
        let stemB = VerificationUtils.normalizeFilenameStem(nameB)
        return !stemA.isEmpty && stemA == stemB && isUniqueAssetStem(stemA)
    }

    static func isUniqueAssetStem(_ stem: String) -> Bool {
        guard !stem.isEmpty else { return false }
        let bytes = Array(stem.utf8)

        var maxDigitRun = 0
        var curDigitRun = 0
        var totalDigits = 0
        var hexChars = 0
        var allHexOrSep = true

        for b in bytes {
            if b >= 48 && b <= 57 {
                totalDigits += 1
                curDigitRun += 1
                if curDigitRun > maxDigitRun { maxDigitRun = curDigitRun }
                hexChars += 1
            } else {
                curDigitRun = 0
                let isHex = (b >= 65 && b <= 70) || (b >= 97 && b <= 102)
                if isHex {
                    hexChars += 1
                } else if b != 45 && b != 95 { // '-' or '_'
                    allHexOrSep = false
                }
            }
        }

        if totalDigits >= 12 || maxDigitRun >= 10 {
            return true
        }
        if allHexOrSep && stem.count >= 32 && hexChars >= 16 {
            return true
        }

        if !stem.contains(where: \.isWhitespace),
           let (prefix, num, digitLen) = splitTrailingCounter(stem),
           digitLen >= 4 {
            let isResolutionSuffix = prefix.hasSuffix("x")
                && prefix.dropLast().last?.isNumber == true
            let isYearOnly = digitLen == 4
                && (1900...2099).contains(num)
                && !isKnownCameraCounterPrefix(prefix)
            let isDateOnly = digitLen == 8 && isValidCompactDate(String(stem.suffix(8)))
            if !isResolutionSuffix && !isYearOnly && !isDateOnly {
                return true
            }
        }
        return false
    }

    static func detectBurstMetadataMismatch(
        localName: String,
        localDate: Date?,
        immichName: String,
        immichDate: Date?
    ) -> String? {
        let stemA = VerificationUtils.normalizeFilenameStem(localName)
        let stemB = VerificationUtils.normalizeFilenameStem(immichName)
        let sameUniqueStem = !stemA.isEmpty && stemA == stemB && isUniqueAssetStem(stemA)
        var signals: [String] = []

        if !sameUniqueStem, let localDate, let immichDate {
            let msA = Int64((localDate.timeIntervalSince1970 * 1000.0).rounded())
            let msB = Int64((immichDate.timeIntervalSince1970 * 1000.0).rounded())
            let diffMs = abs(msA - msB)
            let bothSubsec = (msA % 1000 != 0) && (msB % 1000 != 0)
            let minDiffMs = bothSubsec ? burstMinMsTimestampDiff : burstMinCaptureDiffMs
            if diffMs >= minDiffMs && diffMs <= burstMaxCaptureDiffMs {
                if diffMs % 1000 == 0 {
                    signals.append("촬영시각 \(diffMs / 1000)초 차이")
                } else {
                    signals.append(String(format: "촬영시각 %.2f초 차이", Double(diffMs) / 1000.0))
                }
            }
        }

        if !stemA.isEmpty && !stemB.isEmpty && stemA != stemB,
           let (prefA, numA, _) = splitTrailingCounter(stemA),
           let (prefB, numB, _) = splitTrailingCounter(stemB),
           prefA == prefB {
            let delta = numA >= numB ? (numA - numB) : (numB - numA)
            if delta >= 1 && delta <= burstMaxFilenameSeqDelta {
                signals.append("연번 파일명(\(localName) ↔ \(immichName))")
            }
        }

        guard !signals.isEmpty else { return nil }
        return "연사 의심(\(signals.joined(separator: ", ")))"
    }

    /// Parses Immich duration strings such as `"0:00:03.412000"`, `"01:23.5"`, or `"12.3"`.
    static func parseImmichDurationSeconds(_ raw: String?) -> Double? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let direct = Double(trimmed), direct.isFinite {
            return direct > 0 ? direct : nil
        }

        let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count) else { return nil }
        var total = 0.0
        for part in parts {
            guard let value = Double(part), value.isFinite, value >= 0 else { return nil }
            total = total * 60.0 + value
        }
        return total > 0 ? total : nil
    }

    // MARK: - Private Helpers

    private static func selectPatchDimensions(aspectRatio: Double) -> (Int, Int) {
        if aspectRatio < tallAspectThreshold {
            return (64, 256)
        } else if aspectRatio > wideAspectThreshold {
            return (256, 64)
        } else {
            return (patchLumaSize, patchLumaSize)
        }
    }

    private static func splitTrailingCounter(_ stem: String) -> (String, UInt64, Int)? {
        let bytes = Array(stem.utf8)
        var i = bytes.count
        while i > 0 && bytes[i - 1] >= 48 && bytes[i - 1] <= 57 {
            i -= 1
        }
        let digitLen = bytes.count - i
        let validPrefix = i >= 2 || (i == 1 && ((bytes[0] >= 65 && bytes[0] <= 90) || (bytes[0] >= 97 && bytes[0] <= 122)) && digitLen >= 4)
        guard validPrefix, (2...12).contains(digitLen) else { return nil }
        let prefix = String(decoding: bytes[..<i], as: UTF8.self)
        let digitStr = String(decoding: bytes[i...], as: UTF8.self)
        guard let num = UInt64(digitStr) else { return nil }
        return (prefix, num, digitLen)
    }

    private static func isKnownCameraCounterPrefix(_ prefix: String) -> Bool {
        switch prefix {
        case "img", "img_", "img-", "dsc", "dsc_", "dsc-", "dscf", "dscn", "dscp",
             "cimg", "sam_", "mvi_", "p", "p_", "dji_", "gopr", "gp", "mvimg_", "pxl_", "dcim_":
            return true
        default:
            return false
        }
    }

    private static func isValidCompactDate(_ s: String) -> Bool {
        let bytes = Array(s.utf8)
        guard bytes.count == 8,
              let y = Int(String(decoding: bytes[0..<4], as: UTF8.self)),
              let m = Int(String(decoding: bytes[4..<6], as: UTF8.self)),
              let d = Int(String(decoding: bytes[6..<8], as: UTF8.self)) else {
            return false
        }
        return (1900...2099).contains(y) && (1...12).contains(m) && (1...31).contains(d)
    }

    private static func computePatchMetrics(_ a: ImageSignature, _ b: ImageSignature) -> (Float, Float) {
        guard a.patchW >= patchBlockSize, a.patchH >= patchBlockSize,
              b.patchW >= patchBlockSize, b.patchH >= patchBlockSize,
              a.lumaPatch.count == a.patchW * a.patchH,
              b.lumaPatch.count == b.patchW * b.patchH else {
            return (0, 0)
        }

        let deltaMean = (a.lumaMean - b.lumaMean) * 255.0
        if a.patchW == b.patchW && a.patchH == b.patchH {
            return evalLumaPatchMetrics(a.lumaPatch, b.lumaPatch, w: a.patchW, h: a.patchH, deltaMean: deltaMean)
        }

        let commonW = min(a.patchW, b.patchW)
        let commonH = min(a.patchH, b.patchH)
        let downA = boxDownsampleLuma(a.lumaPatch, srcW: a.patchW, srcH: a.patchH, dstW: commonW, dstH: commonH)
        let downB = boxDownsampleLuma(b.lumaPatch, srcW: b.patchW, srcH: b.patchH, dstW: commonW, dstH: commonH)
        return evalLumaPatchMetrics(downA, downB, w: commonW, h: commonH, deltaMean: deltaMean)
    }

    private static func evalLumaPatchMetrics(
        _ a: [UInt8],
        _ b: [UInt8],
        w: Int,
        h: Int,
        deltaMean: Float
    ) -> (Float, Float) {
        let gridX = w / patchBlockSize
        let gridY = h / patchBlockSize
        var maxMAE: Float = 0
        var hist = Array(repeating: 0, count: 256)
        var totalPx = 0

        for by in 0..<gridY {
            for bx in 0..<gridX {
                var sumAbs: Float = 0
                var count = 0
                for py in 0..<patchBlockSize {
                    let row = (by * patchBlockSize + py) * w
                    let colBase = bx * patchBlockSize
                    for px in 0..<patchBlockSize {
                        let idx = row + colBase + px
                        let diff = abs((Float(a[idx]) - Float(b[idx])) - deltaMean)
                        sumAbs += diff
                        count += 1
                        let bin = min(max(Int(diff.rounded()), 0), 255)
                        hist[bin] += 1
                        totalPx += 1
                    }
                }
                if count > 0 {
                    let mae = min(max(sumAbs / (Float(count) * 255.0), 0), 1)
                    if mae > maxMAE { maxMAE = mae }
                }
            }
        }

        let p98: Float
        if totalPx == 0 {
            p98 = 0
        } else {
            let target = (totalPx * 98 + 99) / 100
            var acc = 0
            var p98Bin = 0
            for bin in 0..<256 {
                acc += hist[bin]
                if acc >= target {
                    p98Bin = bin
                    break
                }
            }
            p98 = min(max(Float(p98Bin) / 255.0, 0), 1)
        }
        return (maxMAE, p98)
    }

    private static func boxDownsampleLuma(
        _ src: [UInt8],
        srcW: Int,
        srcH: Int,
        dstW: Int,
        dstH: Int
    ) -> [UInt8] {
        if srcW == dstW && srcH == dstH { return src }
        var out = Array(repeating: UInt8(0), count: dstW * dstH)
        for y in 0..<dstH {
            let y0 = (y * srcH) / dstH
            let y1 = min(max((y + 1) * srcH / dstH, y0 + 1), srcH)
            for x in 0..<dstW {
                let x0 = (x * srcW) / dstW
                let x1 = min(max((x + 1) * srcW / dstW, x0 + 1), srcW)
                var sum = 0
                var count = 0
                for sy in y0..<y1 {
                    let row = sy * srcW
                    for sx in x0..<x1 {
                        sum += Int(src[row + sx])
                        count += 1
                    }
                }
                out[y * dstW + x] = UInt8(min((sum + count / 2) / max(count, 1), 255))
            }
        }
        return out
    }

    private static func cgOrientation(from uiOrientation: UIImage.Orientation) -> CGImagePropertyOrientation {
        switch uiOrientation {
        case .up: return .up
        case .down: return .down
        case .left: return .left
        case .right: return .right
        case .upMirrored: return .upMirrored
        case .downMirrored: return .downMirrored
        case .leftMirrored: return .leftMirrored
        case .rightMirrored: return .rightMirrored
        @unknown default: return .up
        }
    }

    private static func orientedPixelSize(
        width: Int,
        height: Int,
        orientation: CGImagePropertyOrientation
    ) -> (width: Int, height: Int) {
        switch orientation {
        case .left, .right, .leftMirrored, .rightMirrored:
            return (height, width)
        default:
            return (width, height)
        }
    }

    private static func drawOriented(
        cgImage: CGImage,
        orientation: CGImagePropertyOrientation,
        into context: CGContext,
        dstWidth: Int,
        dstHeight: Int
    ) {
        let w = CGFloat(dstWidth)
        let h = CGFloat(dstHeight)

        context.interpolationQuality = .medium
        context.saveGState()
        var transform = CGAffineTransform.identity
        var drawRect = CGRect(x: 0, y: 0, width: w, height: h)

        switch orientation {
        case .up:
            break
        case .down:
            transform = transform.translatedBy(x: w, y: h).rotated(by: .pi)
        case .left:
            transform = transform.translatedBy(x: w, y: 0).rotated(by: .pi / 2)
            drawRect = CGRect(x: 0, y: 0, width: h, height: w)
        case .right:
            transform = transform.translatedBy(x: 0, y: h).rotated(by: -.pi / 2)
            drawRect = CGRect(x: 0, y: 0, width: h, height: w)
        case .upMirrored:
            transform = transform.translatedBy(x: w, y: 0).scaledBy(x: -1, y: 1)
        case .downMirrored:
            transform = transform.translatedBy(x: 0, y: h).scaledBy(x: 1, y: -1)
        case .leftMirrored:
            transform = transform.translatedBy(x: w, y: h).rotated(by: .pi / 2).scaledBy(x: -1, y: 1)
            drawRect = CGRect(x: 0, y: 0, width: h, height: w)
        case .rightMirrored:
            transform = transform.rotated(by: -.pi / 2).scaledBy(x: -1, y: 1)
            drawRect = CGRect(x: 0, y: 0, width: h, height: w)
        @unknown default:
            break
        }

        context.concatenate(transform)
        context.draw(cgImage, in: drawRect)
        context.restoreGState()
    }

    private static func renderRGBABytes(
        cgImage: CGImage,
        orientation: CGImagePropertyOrientation,
        width: Int,
        height: Int
    ) -> [UInt8]? {
        var buffer = Array(repeating: UInt8(0), count: width * height * 4)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        let ok = buffer.withUnsafeMutableBytes { rawPtr -> Bool in
            guard let base = rawPtr.baseAddress,
                  let context = CGContext(
                    data: base,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                  ) else {
                return false
            }
            drawOriented(cgImage: cgImage, orientation: orientation, into: context, dstWidth: width, dstHeight: height)
            return true
        }
        return ok ? buffer : nil
    }

    private static func renderGrayscaleBytes(
        cgImage: CGImage,
        orientation: CGImagePropertyOrientation,
        width: Int,
        height: Int
    ) -> [UInt8]? {
        var buffer = Array(repeating: UInt8(0), count: width * height)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        let bitmapInfo = CGImageAlphaInfo.none.rawValue

        let ok = buffer.withUnsafeMutableBytes { rawPtr -> Bool in
            guard let base = rawPtr.baseAddress,
                  let context = CGContext(
                    data: base,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                  ) else {
                return false
            }
            drawOriented(cgImage: cgImage, orientation: orientation, into: context, dstWidth: width, dstHeight: height)
            return true
        }
        return ok ? buffer : nil
    }
}
