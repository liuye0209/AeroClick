import CoreGraphics
import Foundation
import Vision

/// Recognized text line from Apple Vision OCR with exact global AX coordinates and normalized display coordinates.
public struct VisionOCRLine: Codable, Sendable, Equatable {
    public let text: String
    public let confidence: Float
    public let boundingBoxAX: CGRect
    public let normalizedFrame: NormalizedRect
    public let normalizedCenter: NormalizedPoint

    public init(
        text: String,
        confidence: Float,
        boundingBoxAX: CGRect,
        normalizedFrame: NormalizedRect,
        normalizedCenter: NormalizedPoint
    ) {
        self.text = text
        self.confidence = confidence
        self.boundingBoxAX = boundingBoxAX
        self.normalizedFrame = normalizedFrame
        self.normalizedCenter = normalizedCenter
    }
}

/// Output of a local Apple Vision OCR pass. Holds zero image buffers once completed.
public struct VisionOCRResult: Sendable, Equatable {
    public let lines: [VisionOCRLine]
    public let elapsedMilliseconds: Double
    public let imagePixelWidth: Int
    public let imagePixelHeight: Int

    public init(
        lines: [VisionOCRLine],
        elapsedMilliseconds: Double,
        imagePixelWidth: Int,
        imagePixelHeight: Int
    ) {
        self.lines = lines
        self.elapsedMilliseconds = elapsedMilliseconds
        self.imagePixelWidth = imagePixelWidth
        self.imagePixelHeight = imagePixelHeight
    }

    public static let empty = VisionOCRResult(
        lines: [],
        elapsedMilliseconds: 0,
        imagePixelWidth: 0,
        imagePixelHeight: 0
    )
}

/// Active-window single-frame Vision OCR + perceptual hash bundle with immediate `CGImage` release.
public struct ActiveWindowOCRScan: Sendable, Equatable {
    public let ocrResult: VisionOCRResult
    public let windowAXFrame: CGRect
    public let frameHash: UInt64?

    public init(ocrResult: VisionOCRResult, windowAXFrame: CGRect, frameHash: UInt64?) {
        self.ocrResult = ocrResult
        self.windowAXFrame = windowAXFrame
        self.frameHash = frameHash
    }
}

/// Local Apple Vision OCR engine using native `VNRecognizeTextRequest` (`.accurate`)
/// supporting Simplified/Traditional Chinese, English, and Japanese with zero third-party dependencies.
public enum VisionOCR: Sendable {
    public static let supportedLanguages: [String] = [
        "zh-Hans",
        "zh-Hant",
        "en-US",
        "ja-JP",
    ]
    public static let defaultMinimumConfidence: Float = 0.25

    /// Converts a Vision normalized bounding box (bottom-left origin, `0...1`) inside `sourceAXFrame`
    /// into exact global AX screen coordinates (top-left origin, Y downward).
    public static func visionBoxToAXRect(_ visionBox: CGRect, sourceAXFrame: CGRect) -> CGRect {
        let clampedMinX = min(max(visionBox.minX, 0), 1)
        let clampedMinY = min(max(visionBox.minY, 0), 1)
        let clampedMaxX = min(max(visionBox.maxX, clampedMinX), 1)
        let clampedMaxY = min(max(visionBox.maxY, clampedMinY), 1)

        let width = clampedMaxX - clampedMinX
        let height = clampedMaxY - clampedMinY
        let axX = sourceAXFrame.minX + clampedMinX * sourceAXFrame.width
        let axY = sourceAXFrame.minY + (1.0 - clampedMaxY) * sourceAXFrame.height
        return CGRect(
            x: axX,
            y: axY,
            width: width * sourceAXFrame.width,
            height: height * sourceAXFrame.height
        )
    }

    /// Runs `VNRecognizeTextRequest` (`.accurate`) inside `autoreleasepool` and returns text lines
    /// mapped to exact AX and `0...1000` display coordinates without retaining `cgImage`.
    public static func recognize(
        in cgImage: CGImage,
        sourceAXFrame: CGRect,
        display: DisplayBounds,
        languages: [String] = supportedLanguages,
        minimumConfidence: Float = defaultMinimumConfidence
    ) throws -> VisionOCRResult {
        try autoreleasepool {
            let startTime = CFAbsoluteTimeGetCurrent()
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = languages
            request.usesLanguageCorrection = true

            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            try handler.perform([request])

            let elapsedMs = max(0, (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0)
            let observations = request.results ?? []

            var lines: [VisionOCRLine] = []
            lines.reserveCapacity(observations.count)

            for observation in observations {
                guard let candidate = observation.topCandidates(1).first else { continue }
                guard candidate.confidence >= minimumConfidence else { continue }
                let trimmed = candidate.string
                    .replacingOccurrences(of: "\n", with: " ")
                    .replacingOccurrences(of: "\r", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }

                let axRect = visionBoxToAXRect(observation.boundingBox, sourceAXFrame: sourceAXFrame)
                guard axRect.width >= 1, axRect.height >= 1 else { continue }

                let topLeftNorm = CoordinateMapper.axToNormalized(
                    CGPoint(x: axRect.minX, y: axRect.minY),
                    on: display
                )
                let bottomRightNorm = CoordinateMapper.axToNormalized(
                    CGPoint(x: axRect.maxX, y: axRect.maxY),
                    on: display
                )
                let normRect = NormalizedRect(
                    x: topLeftNorm.x,
                    y: topLeftNorm.y,
                    width: max(0, bottomRightNorm.x - topLeftNorm.x),
                    height: max(0, bottomRightNorm.y - topLeftNorm.y)
                ).clamped()
                let centerNorm = CoordinateMapper.axToNormalized(
                    CGPoint(x: axRect.midX, y: axRect.midY),
                    on: display
                )

                lines.append(
                    VisionOCRLine(
                        text: trimmed,
                        confidence: candidate.confidence,
                        boundingBoxAX: axRect,
                        normalizedFrame: normRect,
                        normalizedCenter: centerNorm
                    )
                )
            }

            return VisionOCRResult(
                lines: lines,
                elapsedMilliseconds: elapsedMs,
                imagePixelWidth: cgImage.width,
                imagePixelHeight: cgImage.height
            )
        }
    }

    /// Reuses a single active-window `ScreenCaptureKit` frame inside `autoreleasepool` to perform
    /// local Apple Vision OCR and optional perceptual hashing, immediately releasing the `CGImage`.
    public static func recognizeActiveWindow(
        excludingWindowID: CGWindowID,
        display: DisplayBounds,
        maxLongEdge: Int = ScreenCapturer.defaultOCRMaxLongEdge,
        languages: [String] = supportedLanguages,
        minimumConfidence: Float = defaultMinimumConfidence,
        computeFrameHash: Bool = false
    ) async throws -> ActiveWindowOCRScan {
        try await ScreenCapturer.withActiveWindowFrame(
            excludingWindowID: excludingWindowID,
            display: display,
            maxLongEdge: maxLongEdge
        ) { cgImage, windowAXFrame in
            let ocrResult = try recognize(
                in: cgImage,
                sourceAXFrame: windowAXFrame,
                display: display,
                languages: languages,
                minimumConfidence: minimumConfidence
            )
            let frameHash = computeFrameHash ? ImageHasher.dHash(of: cgImage) : nil
            return ActiveWindowOCRScan(
                ocrResult: ocrResult,
                windowAXFrame: windowAXFrame,
                frameHash: frameHash
            )
        }
    }
}
