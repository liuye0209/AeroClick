import AppKit
import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

public enum ScreenCaptureScope: String, Codable, Sendable, Equatable {
    /// Strict default: captures only the foreground active window on the focused display (never multi-display).
    case activeWindowOnly
    /// Explicit local sub-region zoom crop inside the active window.
    case normalizedROI
}

public enum ScreenCaptureError: Error, Sendable, Equatable {
    case displayNotFound
    case hashingFailed
    case scalingFailed
    case jpegEncodingFailed
    case blackOrTransparentFrame
    case secureFieldRedactionUnavailable(String)

    public var errorCode: AeroErrorCode? {
        switch self {
        case .blackOrTransparentFrame: return .screenCaptureBlackFrame
        case .secureFieldRedactionUnavailable: return .perceptionFailed
        default: return nil
        }
    }
}

/// Lightweight pixel-sampling validation result guarding against macOS 15+ silent screen capture revocation.
public struct ScreenFrameValidationResult: Sendable, Equatable {
    public let isValid: Bool
    public let isAllBlack: Bool
    public let isAllTransparent: Bool
    public let maxRGB: UInt8
    public let maxAlpha: UInt8
    public let meanLuminance: Double
    public let errorCode: AeroErrorCode?

    public init(
        isValid: Bool,
        isAllBlack: Bool,
        isAllTransparent: Bool,
        maxRGB: UInt8,
        maxAlpha: UInt8,
        meanLuminance: Double,
        errorCode: AeroErrorCode?
    ) {
        self.isValid = isValid
        self.isAllBlack = isAllBlack
        self.isAllTransparent = isAllTransparent
        self.maxRGB = maxRGB
        self.maxAlpha = maxAlpha
        self.meanLuminance = meanLuminance
        self.errorCode = errorCode
    }
}

/// Fast 16x16 RGBA8 downsampled pixel validator (runs inside `autoreleasepool`, < 0.5 ms).
public enum ScreenFrameValidator: Sendable {
    private static let gridSize = 16
    private static let blackChannelThreshold: UInt8 = 3
    private static let transparentAlphaThreshold: UInt8 = 2

    public static func validate(_ cgImage: CGImage) -> ScreenFrameValidationResult {
        autoreleasepool {
            guard cgImage.width > 0, cgImage.height > 0 else {
                return ScreenFrameValidationResult(
                    isValid: false,
                    isAllBlack: true,
                    isAllTransparent: true,
                    maxRGB: 0,
                    maxAlpha: 0,
                    meanLuminance: 0,
                    errorCode: .screenCaptureBlackFrame
                )
            }

            let pixelCount = gridSize * gridSize
            var pixels = [UInt8](repeating: 0, count: pixelCount * 4)
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            guard let context = CGContext(
                data: &pixels,
                width: gridSize,
                height: gridSize,
                bitsPerComponent: 8,
                bytesPerRow: gridSize * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                return ScreenFrameValidationResult(
                    isValid: false,
                    isAllBlack: true,
                    isAllTransparent: true,
                    maxRGB: 0,
                    maxAlpha: 0,
                    meanLuminance: 0,
                    errorCode: .screenCaptureBlackFrame
                )
            }

            context.interpolationQuality = .low
            context.clear(CGRect(x: 0, y: 0, width: gridSize, height: gridSize))
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: gridSize, height: gridSize))

            var maxRGB: UInt8 = 0
            var maxAlpha: UInt8 = 0
            var luminanceSum: Double = 0

            for idx in 0..<pixelCount {
                let offset = idx * 4
                let r = pixels[offset]
                let g = pixels[offset + 1]
                let b = pixels[offset + 2]
                let a = pixels[offset + 3]
                if a > maxAlpha { maxAlpha = a }
                let localMax = max(r, max(g, b))
                if localMax > maxRGB { maxRGB = localMax }
                luminanceSum += 0.2126 * Double(r) + 0.7152 * Double(g) + 0.0722 * Double(b)
            }

            let meanLum = luminanceSum / Double(pixelCount)
            let allTransparent = maxAlpha <= transparentAlphaThreshold
            let allBlack = !allTransparent && maxRGB <= blackChannelThreshold
            let valid = !allTransparent && !allBlack

            return ScreenFrameValidationResult(
                isValid: valid,
                isAllBlack: allBlack,
                isAllTransparent: allTransparent,
                maxRGB: maxRGB,
                maxAlpha: maxAlpha,
                meanLuminance: meanLum,
                errorCode: valid ? nil : .screenCaptureBlackFrame
            )
        }
    }
}

/// Output of a Tier-2 on-demand screen capture.
/// When `unchanged == true`, `jpegData` is `nil` so callers skip sending duplicate image tokens.
public struct ScreenCaptureResult: Sendable, Equatable {
    public let jpegData: Data?
    public let dHash: UInt64
    public let unchanged: Bool
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let roiRect: CGRect

    public init(
        jpegData: Data?,
        dHash: UInt64,
        unchanged: Bool,
        pixelWidth: Int,
        pixelHeight: Int,
        roiRect: CGRect
    ) {
        self.jpegData = jpegData
        self.dHash = dHash
        self.unchanged = unchanged
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.roiRect = roiRect
    }
}

/// Lightweight descriptors used to decide how `SCContentFilter` excludes all AeroClick windows.
public struct CaptureAppDescriptor: Sendable, Equatable {
    public let processID: pid_t
    public let bundleIdentifier: String

    public init(processID: pid_t, bundleIdentifier: String) {
        self.processID = processID
        self.bundleIdentifier = bundleIdentifier
    }
}

public struct CaptureWindowDescriptor: Sendable, Equatable {
    public let windowID: CGWindowID
    public let owningProcessID: pid_t?

    public init(windowID: CGWindowID, owningProcessID: pid_t?) {
        self.windowID = windowID
        self.owningProcessID = owningProcessID
    }
}

public enum SelfWindowExclusionDecision: Sendable, Equatable {
    case excludeApplications(processIDs: [pid_t])
    case excludeWindows(windowIDs: [CGWindowID])
}

/// Resolves `SCContentFilter` self-exclusion preferring application-level exclusion (covers Overlay,
/// Notch Capsule, Control Panel, and any future window) with a safe per-window PID fallback.
public enum SelfWindowExclusionResolver: Sendable {
    public static func resolve(
        applications: [CaptureAppDescriptor],
        windows: [CaptureWindowDescriptor],
        ownPID: pid_t,
        ownBundleIdentifier: String?,
        explicitExcludedWindowID: CGWindowID
    ) -> SelfWindowExclusionDecision {
        let matchingAppPIDs = applications.compactMap { app -> pid_t? in
            if app.processID == ownPID {
                return app.processID
            }
            if let ownBundleIdentifier,
               !ownBundleIdentifier.isEmpty,
               app.bundleIdentifier == ownBundleIdentifier
            {
                return app.processID
            }
            return nil
        }
        if !matchingAppPIDs.isEmpty {
            return .excludeApplications(processIDs: matchingAppPIDs)
        }

        let fallbackWindowIDs = windows.compactMap { window -> CGWindowID? in
            if window.owningProcessID == ownPID || window.windowID == explicitExcludedWindowID {
                return window.windowID
            }
            return nil
        }
        return .excludeWindows(windowIDs: fallbackWindowIDs)
    }
}

/// Paints `AXSecureTextField` screen regions opaque black on captured frames inside `autoreleasepool`
/// before any OCR or JPEG encoding runs. Zero-copy passthrough when no sensitive rect intersects.
public enum SensitiveRegionRedactor: Sendable {
    private static let paddingPixels: CGFloat = 2

    public static func redact(
        _ cgImage: CGImage,
        capturedAXRect: CGRect,
        sensitiveAXRects: [CGRect]
    ) -> CGImage {
        let pixelRects = computeRedactionPixelRects(
            imageWidth: cgImage.width,
            imageHeight: cgImage.height,
            capturedAXRect: capturedAXRect,
            sensitiveAXRects: sensitiveAXRects
        )
        guard !pixelRects.isEmpty else {
            return cgImage
        }
        return renderRedactedImage(cgImage, pixelRects: pixelRects) ?? cgImage
    }

    /// Fail-closed redaction requiring an explicit `SecureFieldLookupResult`.
    /// Rejects `.unavailable` and any failed redaction render instead of passing through unredacted pixels.
    public static func redact(
        _ cgImage: CGImage,
        capturedAXRect: CGRect,
        lookupResult: SecureFieldLookupResult
    ) throws -> CGImage {
        switch lookupResult {
        case let .unavailable(reason):
            AeroLogger.perception.error(
                "Blocked screenshot redaction [PERCEPTION_FAILED] secure-field lookup unavailable (reason=\(reason, privacy: .public))"
            )
            throw ScreenCaptureError.secureFieldRedactionUnavailable(reason)
        case let .verified(sensitiveAXRects):
            let pixelRects = computeRedactionPixelRects(
                imageWidth: cgImage.width,
                imageHeight: cgImage.height,
                capturedAXRect: capturedAXRect,
                sensitiveAXRects: sensitiveAXRects
            )
            guard !pixelRects.isEmpty else {
                return cgImage
            }
            guard let redacted = renderRedactedImage(cgImage, pixelRects: pixelRects) else {
                AeroLogger.perception.error(
                    "Blocked screenshot redaction [PERCEPTION_FAILED] failed to render opaque mask"
                )
                throw ScreenCaptureError.secureFieldRedactionUnavailable("redaction_render_failed")
            }
            return redacted
        }
    }

    private static func computeRedactionPixelRects(
        imageWidth widthInt: Int,
        imageHeight heightInt: Int,
        capturedAXRect: CGRect,
        sensitiveAXRects: [CGRect]
    ) -> [CGRect] {
        guard !sensitiveAXRects.isEmpty,
              widthInt > 0, heightInt > 0,
              capturedAXRect.width > 0, capturedAXRect.height > 0
        else {
            return []
        }

        let imageWidth = CGFloat(widthInt)
        let imageHeight = CGFloat(heightInt)
        let imageBounds = CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight)

        var pixelRects: [CGRect] = []
        pixelRects.reserveCapacity(sensitiveAXRects.count)

        for axRect in sensitiveAXRects {
            let intersection = capturedAXRect.intersection(axRect)
            guard !intersection.isNull, intersection.width > 0, intersection.height > 0 else {
                continue
            }
            let relX = (intersection.minX - capturedAXRect.minX) / capturedAXRect.width
            let relYTop = (intersection.minY - capturedAXRect.minY) / capturedAXRect.height
            let relW = intersection.width / capturedAXRect.width
            let relH = intersection.height / capturedAXRect.height

            let pxX = relX * imageWidth
            let pxW = relW * imageWidth
            let pxH = relH * imageHeight
            let pxY = imageHeight - (relYTop + relH) * imageHeight

            let padded = CGRect(x: pxX, y: pxY, width: pxW, height: pxH)
                .insetBy(dx: -paddingPixels, dy: -paddingPixels)
                .integral
                .intersection(imageBounds)
            if !padded.isNull, padded.width >= 1, padded.height >= 1 {
                pixelRects.append(padded)
            }
        }
        return pixelRects
    }

    private static func renderRedactedImage(
        _ cgImage: CGImage,
        pixelRects: [CGRect]
    ) -> CGImage? {
        let imageBounds = CGRect(x: 0, y: 0, width: CGFloat(cgImage.width), height: CGFloat(cgImage.height))
        return autoreleasepool {
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            guard let context = CGContext(
                data: nil,
                width: cgImage.width,
                height: cgImage.height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                return nil
            }

            context.draw(cgImage, in: imageBounds)
            context.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
            for rect in pixelRects {
                context.fill(rect)
            }
            return context.makeImage()
        }
    }
}

/// Tier-2 on-demand ScreenCaptureKit ROI capturer that excludes all AeroClick windows,
/// redacts `AXSecureTextField` regions, downscales to <=1024px long edge, encodes JPEG 0.7 inside `autoreleasepool`, and deduplicates via dHash.
public enum ScreenCapturer: Sendable {
    public static let defaultMaxLongEdge = 1024
    public static let defaultOCRMaxLongEdge = 1600
    public static let defaultJPEGQuality = 0.7

    /// Computes aspect-preserving target pixel dimensions capped at `maxLongEdge`, without upscaling.
    public static func scaledDimensions(
        width: Int,
        height: Int,
        maxLongEdge: Int = defaultMaxLongEdge
    ) -> (width: Int, height: Int) {
        guard width > 0, height > 0, maxLongEdge > 0 else { return (0, 0) }
        let longEdge = max(width, height)
        guard longEdge > maxLongEdge else { return (width, height) }
        let scale = Double(maxLongEdge) / Double(longEdge)
        let scaledW = max(1, Int((Double(width) * scale).rounded()))
        let scaledH = max(1, Int((Double(height) * scale).rounded()))
        return (scaledW, scaledH)
    }

    /// Converts an active window's global AX frame into a display-local ROI rect for `SCStreamConfiguration.sourceRect`.
    /// Falls back to the full display bounds if `windowAXFrame` is `nil` or does not intersect the display.
    public static func computeDisplayLocalROI(
        windowAXFrame: CGRect?,
        displayAXFrame: CGRect
    ) -> CGRect {
        let fullLocal = CGRect(origin: .zero, size: displayAXFrame.size)
        guard let windowAXFrame, !windowAXFrame.isEmpty else {
            return fullLocal
        }
        let intersection = displayAXFrame.intersection(windowAXFrame)
        guard !intersection.isNull, !intersection.isEmpty else {
            return fullLocal
        }
        return CGRect(
            x: intersection.origin.x - displayAXFrame.origin.x,
            y: intersection.origin.y - displayAXFrame.origin.y,
            width: intersection.width,
            height: intersection.height
        )
    }

    /// Downscales a `CGImage` to <= `maxLongEdge`, hashes it, and encodes JPEG 0.7 only if changed beyond `hammingThreshold`.
    /// All intermediate image buffers are released inside `autoreleasepool`.
    public static func processCapturedImage(
        _ cgImage: CGImage,
        previousHash: UInt64?,
        roiRect: CGRect = .zero,
        maxLongEdge: Int = defaultMaxLongEdge,
        jpegQuality: Double = defaultJPEGQuality,
        hammingThreshold: Int = ImageHasher.defaultUnchangedThreshold
    ) throws -> ScreenCaptureResult {
        try autoreleasepool {
            let validation = ScreenFrameValidator.validate(cgImage)
            guard validation.isValid else {
                AeroLogger.perception.error(
                    "Rejected captured frame [SCREEN_CAPTURE_BLACK_FRAME] (allBlack=\(validation.isAllBlack, privacy: .public), allTransparent=\(validation.isAllTransparent, privacy: .public), maxRGB=\(validation.maxRGB, privacy: .public), maxAlpha=\(validation.maxAlpha, privacy: .public))"
                )
                throw ScreenCaptureError.blackOrTransparentFrame
            }

            guard let hash = ImageHasher.dHash(of: cgImage) else {
                throw ScreenCaptureError.hashingFailed
            }

            let target = scaledDimensions(
                width: cgImage.width,
                height: cgImage.height,
                maxLongEdge: maxLongEdge
            )
            guard target.width > 0, target.height > 0 else {
                throw ScreenCaptureError.scalingFailed
            }

            if let previousHash,
               ImageHasher.isUnchanged(previousHash, hash, threshold: hammingThreshold)
            {
                return ScreenCaptureResult(
                    jpegData: nil,
                    dHash: hash,
                    unchanged: true,
                    pixelWidth: target.width,
                    pixelHeight: target.height,
                    roiRect: roiRect
                )
            }

            let finalImage: CGImage
            if target.width == cgImage.width && target.height == cgImage.height {
                finalImage = cgImage
            } else {
                guard let resized = resizeImage(cgImage, width: target.width, height: target.height) else {
                    throw ScreenCaptureError.scalingFailed
                }
                finalImage = resized
            }

            guard let jpegData = encodeJPEG(finalImage, quality: jpegQuality) else {
                throw ScreenCaptureError.jpegEncodingFailed
            }

            return ScreenCaptureResult(
                jpegData: jpegData,
                dHash: hash,
                unchanged: false,
                pixelWidth: target.width,
                pixelHeight: target.height,
                roiRect: roiRect
            )
        }
    }

    /// Crops a `NormalizedRect` (0...1000) sub-region from a captured `CGImage`, then downscales to <= `maxLongEdge`,
    /// hashes, and encodes JPEG 0.7. Reserved for local ROI zoom inspection without sending full multi-screen frames.
    public static func processZoomedROI(
        _ cgImage: CGImage,
        normalizedROI: NormalizedRect,
        previousHash: UInt64? = nil,
        maxLongEdge: Int = defaultMaxLongEdge,
        jpegQuality: Double = defaultJPEGQuality,
        hammingThreshold: Int = ImageHasher.defaultUnchangedThreshold
    ) throws -> ScreenCaptureResult {
        let clamped = normalizedROI.clamped()
        let pixelRect = CGRect(
            x: (CGFloat(clamped.x) / 1000.0) * CGFloat(cgImage.width),
            y: (CGFloat(clamped.y) / 1000.0) * CGFloat(cgImage.height),
            width: (CGFloat(clamped.width) / 1000.0) * CGFloat(cgImage.width),
            height: (CGFloat(clamped.height) / 1000.0) * CGFloat(cgImage.height)
        ).integral

        let imageBounds = CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height)
        let clipped = imageBounds.intersection(pixelRect)
        guard !clipped.isNull, clipped.width >= 1, clipped.height >= 1,
              let cropped = cgImage.cropping(to: clipped)
        else {
            throw ScreenCaptureError.scalingFailed
        }

        return try processCapturedImage(
            cropped,
            previousHash: previousHash,
            roiRect: clipped,
            maxLongEdge: maxLongEdge,
            jpegQuality: jpegQuality,
            hammingThreshold: hammingThreshold
        )
    }

    /// Captures an explicit normalized ROI (`0...1000` relative to the active window on the focused display)
    /// via `ScreenCaptureKit`, excluding AeroClick's own overlay window.
    public static func captureNormalizedROI(
        region: NormalizedRect,
        excludingWindowID: CGWindowID,
        display: DisplayBounds,
        previousHash: UInt64? = nil,
        maxLongEdge: Int = defaultMaxLongEdge,
        jpegQuality: Double = defaultJPEGQuality,
        hammingThreshold: Int = ImageHasher.defaultUnchangedThreshold,
        secureFieldLookup: @Sendable () async -> SecureFieldLookupResult = {
            await AXTreeExtractor.captureFocusedWindowSecureFieldFramesAsync()
        }
    ) async throws -> ScreenCaptureResult {
        let clamped = region.clamped()
        guard clamped.width > 0, clamped.height > 0 else {
            throw ScreenCaptureError.scalingFailed
        }

        let (targetDisplay, contentFilter, activeLocalROI) = try await resolveActiveWindowCaptureTarget(
            excludingWindowID: excludingWindowID,
            display: display
        )

        let subROI = CGRect(
            x: activeLocalROI.origin.x + (CGFloat(clamped.x) / 1000.0) * activeLocalROI.width,
            y: activeLocalROI.origin.y + (CGFloat(clamped.y) / 1000.0) * activeLocalROI.height,
            width: (CGFloat(clamped.width) / 1000.0) * activeLocalROI.width,
            height: (CGFloat(clamped.height) / 1000.0) * activeLocalROI.height
        )
        guard subROI.width >= 1, subROI.height >= 1 else {
            throw ScreenCaptureError.scalingFailed
        }

        return try await captureDisplayRegion(
            targetDisplay: targetDisplay,
            contentFilter: contentFilter,
            localROI: subROI,
            previousHash: previousHash,
            maxLongEdge: maxLongEdge,
            jpegQuality: jpegQuality,
            hammingThreshold: hammingThreshold,
            secureFieldLookup: secureFieldLookup
        )
    }

    /// Captures the foreground active window ROI via `ScreenCaptureKit`, excluding all AeroClick windows.
    public static func captureActiveWindowROI(
        excludingWindowID: CGWindowID,
        display: DisplayBounds,
        previousHash: UInt64? = nil,
        maxLongEdge: Int = defaultMaxLongEdge,
        jpegQuality: Double = defaultJPEGQuality,
        hammingThreshold: Int = ImageHasher.defaultUnchangedThreshold,
        secureFieldLookup: @Sendable () async -> SecureFieldLookupResult = {
            await AXTreeExtractor.captureFocusedWindowSecureFieldFramesAsync()
        }
    ) async throws -> ScreenCaptureResult {
        let (targetDisplay, contentFilter, localROI) = try await resolveActiveWindowCaptureTarget(
            excludingWindowID: excludingWindowID,
            display: display
        )

        return try await captureDisplayRegion(
            targetDisplay: targetDisplay,
            contentFilter: contentFilter,
            localROI: localROI,
            previousHash: previousHash,
            maxLongEdge: maxLongEdge,
            jpegQuality: jpegQuality,
            hammingThreshold: hammingThreshold,
            secureFieldLookup: secureFieldLookup
        )
    }

    /// Captures a single active-window `CGImage` via `ScreenCaptureKit` (excluding all AeroClick windows
    /// and redacting visible `AXSecureTextField` regions), runs `body(cgImage, windowAXFrame)` inside
    /// an `autoreleasepool`, and drops the `CGImage` immediately on return.
    public static func withActiveWindowFrame<T: Sendable>(
        excludingWindowID: CGWindowID,
        display: DisplayBounds,
        maxLongEdge: Int = defaultOCRMaxLongEdge,
        secureFieldLookup: @Sendable () async -> SecureFieldLookupResult = {
            await AXTreeExtractor.captureFocusedWindowSecureFieldFramesAsync()
        },
        body: @Sendable (CGImage, CGRect) throws -> T
    ) async throws -> T {
        let (targetDisplay, filter, localROI) = try await resolveActiveWindowCaptureTarget(
            excludingWindowID: excludingWindowID,
            display: display
        )

        let config = SCStreamConfiguration()
        config.sourceRect = localROI
        let targetPixels = scaledDimensions(
            width: Int(localROI.width.rounded()),
            height: Int(localROI.height.rounded()),
            maxLongEdge: maxLongEdge
        )
        config.width = max(1, targetPixels.width)
        config.height = max(1, targetPixels.height)
        config.scalesToFit = true
        config.showsCursor = false

        let windowAXFrame = CGRect(
            x: targetDisplay.frame.origin.x + localROI.origin.x,
            y: targetDisplay.frame.origin.y + localROI.origin.y,
            width: localROI.width,
            height: localROI.height
        )

        let lookupResult = await secureFieldLookup()
        try ensureSecureFieldLookupVerified(lookupResult, context: "OCR frame")

        let capturedImage = try await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: config
        )

        return try finalizeActiveWindowFrame(
            capturedImage,
            windowAXFrame: windowAXFrame,
            lookupResult: lookupResult,
            body: body
        )
    }

    static func withActiveWindowFrame<T: Sendable>(
        windowAXFrame: CGRect,
        secureFieldLookup: @Sendable () async -> SecureFieldLookupResult,
        captureImage: @Sendable () async throws -> CGImage,
        body: @Sendable (CGImage, CGRect) throws -> T
    ) async throws -> T {
        let lookupResult = await secureFieldLookup()
        try ensureSecureFieldLookupVerified(lookupResult, context: "OCR frame")
        let capturedImage = try await captureImage()
        return try finalizeActiveWindowFrame(
            capturedImage,
            windowAXFrame: windowAXFrame,
            lookupResult: lookupResult,
            body: body
        )
    }

    private static func resolveActiveWindowCaptureTarget(
        excludingWindowID: CGWindowID,
        display: DisplayBounds
    ) async throws -> (SCDisplay, SCContentFilter, CGRect) {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownBundleID = Bundle.main.bundleIdentifier

        let frontmostPID = await MainActor.run { () -> pid_t? in
            guard let app = NSWorkspace.shared.frontmostApplication,
                  app.processIdentifier != ownPID,
                  app.bundleIdentifier != ownBundleID
            else {
                return nil
            }
            return app.processIdentifier
        }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let displayAXFrame = CoordinateMapper.displayAXFrame(for: display)

        guard let targetDisplay = content.displays.first(where: { scDisplay in
            abs(scDisplay.frame.origin.x - displayAXFrame.origin.x) < 2
                && abs(scDisplay.frame.origin.y - displayAXFrame.origin.y) < 2
        }) ?? content.displays.first else {
            throw ScreenCaptureError.displayNotFound
        }

        let appDescriptors = content.applications.map {
            CaptureAppDescriptor(processID: $0.processID, bundleIdentifier: $0.bundleIdentifier)
        }
        let windowDescriptors = content.windows.map {
            CaptureWindowDescriptor(windowID: $0.windowID, owningProcessID: $0.owningApplication?.processID)
        }
        let exclusionDecision = SelfWindowExclusionResolver.resolve(
            applications: appDescriptors,
            windows: windowDescriptors,
            ownPID: ownPID,
            ownBundleIdentifier: ownBundleID,
            explicitExcludedWindowID: excludingWindowID
        )

        let filter: SCContentFilter
        switch exclusionDecision {
        case let .excludeApplications(processIDs):
            let pidSet = Set(processIDs)
            let excludedApps = content.applications.filter { pidSet.contains($0.processID) }
            filter = SCContentFilter(
                display: targetDisplay,
                excludingApplications: excludedApps,
                exceptingWindows: []
            )
        case let .excludeWindows(windowIDs):
            let idSet = Set(windowIDs)
            let excludedWindows = content.windows.filter { idSet.contains($0.windowID) }
            filter = SCContentFilter(display: targetDisplay, excludingWindows: excludedWindows)
        }

        let activeWindowFrame: CGRect? = {
            guard let pid = frontmostPID else { return nil }
            return content.windows.first(where: { window in
                window.owningApplication?.processID == pid
                    && window.owningApplication?.processID != ownPID
                    && window.windowID != excludingWindowID
                    && window.isOnScreen
                    && window.frame.width > 10
                    && window.frame.height > 10
            })?.frame
        }()

        let localROI = computeDisplayLocalROI(
            windowAXFrame: activeWindowFrame,
            displayAXFrame: targetDisplay.frame
        )

        return (targetDisplay, filter, localROI)
    }

    private static func captureDisplayRegion(
        targetDisplay: SCDisplay,
        contentFilter: SCContentFilter,
        localROI: CGRect,
        previousHash: UInt64?,
        maxLongEdge: Int,
        jpegQuality: Double,
        hammingThreshold: Int,
        secureFieldLookup: @Sendable () async -> SecureFieldLookupResult
    ) async throws -> ScreenCaptureResult {
        let config = SCStreamConfiguration()
        config.sourceRect = localROI
        let targetPixels = scaledDimensions(
            width: Int(localROI.width.rounded()),
            height: Int(localROI.height.rounded()),
            maxLongEdge: maxLongEdge
        )
        config.width = max(1, targetPixels.width)
        config.height = max(1, targetPixels.height)
        config.scalesToFit = true
        config.showsCursor = false

        let capturedAXRect = CGRect(
            x: targetDisplay.frame.origin.x + localROI.origin.x,
            y: targetDisplay.frame.origin.y + localROI.origin.y,
            width: localROI.width,
            height: localROI.height
        )
        let lookupResult = await secureFieldLookup()
        try ensureSecureFieldLookupVerified(lookupResult, context: "display")

        let capturedImage = try await SCScreenshotManager.captureImage(
            contentFilter: contentFilter,
            configuration: config
        )

        return try finalizeDisplayCapture(
            capturedImage,
            capturedAXRect: capturedAXRect,
            localROI: localROI,
            lookupResult: lookupResult,
            previousHash: previousHash,
            maxLongEdge: maxLongEdge,
            jpegQuality: jpegQuality,
            hammingThreshold: hammingThreshold
        )
    }

    static func captureDisplayRegion(
        capturedAXRect: CGRect,
        localROI: CGRect,
        previousHash: UInt64?,
        maxLongEdge: Int = defaultMaxLongEdge,
        jpegQuality: Double = defaultJPEGQuality,
        hammingThreshold: Int = ImageHasher.defaultUnchangedThreshold,
        secureFieldLookup: @Sendable () async -> SecureFieldLookupResult,
        captureImage: @Sendable () async throws -> CGImage
    ) async throws -> ScreenCaptureResult {
        let lookupResult = await secureFieldLookup()
        try ensureSecureFieldLookupVerified(lookupResult, context: "display")
        let capturedImage = try await captureImage()
        return try finalizeDisplayCapture(
            capturedImage,
            capturedAXRect: capturedAXRect,
            localROI: localROI,
            lookupResult: lookupResult,
            previousHash: previousHash,
            maxLongEdge: maxLongEdge,
            jpegQuality: jpegQuality,
            hammingThreshold: hammingThreshold
        )
    }

    private static func ensureSecureFieldLookupVerified(
        _ lookupResult: SecureFieldLookupResult,
        context: String
    ) throws {
        if case let .unavailable(reason) = lookupResult {
            AeroLogger.perception.error(
                "Blocked \(context, privacy: .public) capture [PERCEPTION_FAILED] secure-field lookup unavailable (reason=\(reason, privacy: .public))"
            )
            throw ScreenCaptureError.secureFieldRedactionUnavailable(reason)
        }
    }

    private static func finalizeActiveWindowFrame<T: Sendable>(
        _ capturedImage: CGImage,
        windowAXFrame: CGRect,
        lookupResult: SecureFieldLookupResult,
        body: @Sendable (CGImage, CGRect) throws -> T
    ) throws -> T {
        try autoreleasepool {
            let validation = ScreenFrameValidator.validate(capturedImage)
            guard validation.isValid else {
                AeroLogger.perception.error(
                    "Rejected OCR frame [SCREEN_CAPTURE_BLACK_FRAME] (allBlack=\(validation.isAllBlack, privacy: .public), allTransparent=\(validation.isAllTransparent, privacy: .public))"
                )
                throw ScreenCaptureError.blackOrTransparentFrame
            }
            let redactedImage = try SensitiveRegionRedactor.redact(
                capturedImage,
                capturedAXRect: windowAXFrame,
                lookupResult: lookupResult
            )
            return try body(redactedImage, windowAXFrame)
        }
    }

    private static func finalizeDisplayCapture(
        _ capturedImage: CGImage,
        capturedAXRect: CGRect,
        localROI: CGRect,
        lookupResult: SecureFieldLookupResult,
        previousHash: UInt64?,
        maxLongEdge: Int,
        jpegQuality: Double,
        hammingThreshold: Int
    ) throws -> ScreenCaptureResult {
        try autoreleasepool {
            let validation = ScreenFrameValidator.validate(capturedImage)
            guard validation.isValid else {
                AeroLogger.perception.error(
                    "Rejected captured frame [SCREEN_CAPTURE_BLACK_FRAME] (allBlack=\(validation.isAllBlack, privacy: .public), allTransparent=\(validation.isAllTransparent, privacy: .public), maxRGB=\(validation.maxRGB, privacy: .public), maxAlpha=\(validation.maxAlpha, privacy: .public))"
                )
                throw ScreenCaptureError.blackOrTransparentFrame
            }
            let redactedImage = try SensitiveRegionRedactor.redact(
                capturedImage,
                capturedAXRect: capturedAXRect,
                lookupResult: lookupResult
            )
            return try processCapturedImage(
                redactedImage,
                previousHash: previousHash,
                roiRect: localROI,
                maxLongEdge: maxLongEdge,
                jpegQuality: jpegQuality,
                hammingThreshold: hammingThreshold
            )
        }
    }

    // MARK: - Private CoreGraphics / ImageIO Helpers

    private static func resizeImage(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        let colorSpace = image.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        let targetColorSpace = (colorSpace.model == .rgb) ? colorSpace : CGColorSpaceCreateDeviceRGB()

        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: targetColorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    private static func encodeJPEG(_ image: CGImage, quality: Double) -> Data? {
        let clampedQuality = min(max(quality, 0.1), 1.0)
        let mutableData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            mutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: clampedQuality,
        ]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return mutableData as Data
    }
}
