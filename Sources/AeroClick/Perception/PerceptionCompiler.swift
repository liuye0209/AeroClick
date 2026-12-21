import AppKit
import CoreGraphics
import Foundation

public enum SoMElementSource: String, Codable, Sendable, Equatable {
    case ax
    case ocr
    case fused
}

public enum SoMElementKind: String, Codable, Sendable, Equatable {
    case btn
    case input
    case link
    case tab
    case menu
    case check
    case item
    case text
}

/// Single Set-of-Mark (SoM) indexed UI element stored locally with exact screen coordinates.
/// Coordinates stay strictly local.
public struct SoMElement: Codable, Sendable, Equatable, Identifiable {
    public internal(set) var value: String?
    public internal(set) var enabled = true
    public internal(set) var layer = "main"
    public let id: Int
    public let kind: SoMElementKind
    public let label: String
    public let source: SoMElementSource
    public let axFrame: CGRect
    public let axCenter: CGPoint
    public let normalizedFrame: NormalizedRect
    public let normalizedCenter: NormalizedPoint

    public init(
        id: Int,
        kind: SoMElementKind,
        label: String,
        source: SoMElementSource,
        axFrame: CGRect,
        axCenter: CGPoint,
        normalizedFrame: NormalizedRect,
        normalizedCenter: NormalizedPoint
    ) {
        self.id = id
        self.kind = kind
        self.label = label
        self.source = source
        self.axFrame = axFrame
        self.axCenter = axCenter
        self.normalizedFrame = normalizedFrame
        self.normalizedCenter = normalizedCenter
    }

    public var manifestToken: String {
        let escaped = label.replacingOccurrences(of: "\"", with: "'")
        let state = value.map { " value=\"\($0.replacingOccurrences(of: "\"", with: "'"))\"" } ?? ""
        return "[\(id)] \(kind.rawValue) \"\(escaped)\"\(state) enabled=\(enabled) layer=\(layer)"
    }
}

/// Local `id -> exact screen coordinate` lookup table backing `clickElement(id)` and local OCR search.
public struct SoMElementMap: Sendable, Equatable {
    public let elements: [SoMElement]
    private let lookup: [Int: SoMElement]

    public init(elements: [SoMElement]) {
        self.elements = elements
        var table: [Int: SoMElement] = [:]
        table.reserveCapacity(elements.count)
        for element in elements {
            table[element.id] = element
        }
        self.lookup = table
    }

    public static let empty = SoMElementMap(elements: [])

    public var isEmpty: Bool {
        elements.isEmpty
    }

    public var count: Int {
        elements.count
    }

    public func element(for id: Int) -> SoMElement? {
        lookup[id]
    }

    public func axCenter(for id: Int) -> CGPoint? {
        lookup[id]?.axCenter
    }

    public func normalizedCenter(for id: Int) -> NormalizedPoint? {
        lookup[id]?.normalizedCenter
    }

    public func findFirst(matching predicate: (SoMElement) -> Bool) -> SoMElement? {
        elements.first(where: predicate)
    }

    public func fuzzyFind(text query: String) -> SoMElement? {
        let normalizedQuery = Self.normalizeForFuzzyMatch(query)
        guard !normalizedQuery.isEmpty else { return nil }
        return elements.first { element in
            Self.fuzzyMatches(text: element.label, normalizedQuery: normalizedQuery)
        }
    }

    public static func fuzzyMatches(text: String, query: String) -> Bool {
        let normalizedQuery = normalizeForFuzzyMatch(query)
        guard !normalizedQuery.isEmpty else { return false }
        return fuzzyMatches(text: text, normalizedQuery: normalizedQuery)
    }

    private static func fuzzyMatches(text: String, normalizedQuery: String) -> Bool {
        let normalizedText = normalizeForFuzzyMatch(text)
        guard !normalizedText.isEmpty else { return false }
        if normalizedText.contains(normalizedQuery) {
            return true
        }
        let compactText = normalizedText.replacingOccurrences(of: " ", with: "")
        let compactQuery = normalizedQuery.replacingOccurrences(of: " ", with: "")
        return !compactQuery.isEmpty && compactText.contains(compactQuery)
    }

    private static func normalizeForFuzzyMatch(_ raw: String) -> String {
        raw.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

public struct PerceptionCompilerPolicy: Sendable, Equatable {
    public let maxElements: Int
    public let iouDeduplicationThreshold: Double
    public let containmentDeduplicationThreshold: Double
    public let centerDistanceDeduplicationPx: CGFloat
    public let axTimeoutSeconds: Float

    public init(
        maxElements: Int = 60,
        iouDeduplicationThreshold: Double = 0.45,
        containmentDeduplicationThreshold: Double = 0.70,
        centerDistanceDeduplicationPx: CGFloat = 24.0,
        axTimeoutSeconds: Float = AXTreeExtractor.defaultMessagingTimeoutSeconds
    ) {
        self.maxElements = min(60, max(1, maxElements))
        self.iouDeduplicationThreshold = min(max(iouDeduplicationThreshold, 0.1), 1.0)
        self.containmentDeduplicationThreshold = min(max(containmentDeduplicationThreshold, 0.2), 1.0)
        self.centerDistanceDeduplicationPx = max(4, centerDistanceDeduplicationPx)
        self.axTimeoutSeconds = max(0.02, axTimeoutSeconds)
    }

    public static let `default` = PerceptionCompilerPolicy()
}

/// Compiled local perception payload ready for zero-image fast-brain prompts and exact local clicking.
public struct CompiledPerception: Sendable, Equatable {
    var pool: [SoMElement] = []
    var pageSize = 60
    public let appName: String
    public let bundleIdentifier: String?
    public let windowTitle: String?
    public let windowAXFrame: CGRect
    public internal(set) var elementMap: SoMElementMap
    public internal(set) var manifest: String
    public internal(set) var estimatedTokens: Int
    public let axNodeCount: Int
    public let ocrLineCount: Int
    public internal(set) var fusedElementCount: Int
    public let ocrElapsedMilliseconds: Double
    public let axTimedOutOrUnavailable: Bool
    public let windowID: CGWindowID?
    public let frameHash: UInt64?
    public let perceptionError: AeroErrorCode?

    public init(
        appName: String,
        bundleIdentifier: String?,
        windowTitle: String?,
        windowAXFrame: CGRect,
        elementMap: SoMElementMap,
        manifest: String,
        estimatedTokens: Int,
        axNodeCount: Int,
        ocrLineCount: Int,
        fusedElementCount: Int,
        ocrElapsedMilliseconds: Double,
        axTimedOutOrUnavailable: Bool,
        windowID: CGWindowID? = nil,
        frameHash: UInt64? = nil,
        perceptionError: AeroErrorCode? = nil
    ) {
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.windowTitle = windowTitle
        self.windowAXFrame = windowAXFrame
        self.elementMap = elementMap
        self.manifest = manifest
        self.estimatedTokens = estimatedTokens
        self.axNodeCount = axNodeCount
        self.ocrLineCount = ocrLineCount
        self.fusedElementCount = fusedElementCount
        self.ocrElapsedMilliseconds = ocrElapsedMilliseconds
        self.axTimedOutOrUnavailable = axTimedOutOrUnavailable
        self.windowID = windowID
        self.frameHash = frameHash
        self.perceptionError = perceptionError
    }

    public var formattedPromptBlock: String {
        let windowSuffix = windowTitle.map { " — \($0)" } ?? ""
        let header = "# \(appName)\(windowSuffix)"
        return manifest.isEmpty ? header : "\(header)\n\(manifest)"
    }
}

/// Local Perception Compiler replacing the legacy binary AX/Vision switch:
/// fuses safe timeout-guarded AX controls with Apple Vision local OCR lines into a deduplicated,
/// coordinate-free Set-of-Mark (SoM) manifest while maintaining an exact local `id -> screen coord` map.
/// Low-resolution screenshots are ONLY captured when the model explicitly requests `look(roi?)`.
public enum PerceptionCompiler: Sendable {
    private static let maxLabelLength = 48
    private static let rowQuantizationPx: CGFloat = 16

    private struct Candidate {
        var kind: SoMElementKind
        var label: String
        var source: SoMElementSource
        var value: String? = nil
        var enabled = true
        var layer = "main"
        var axFrame: CGRect
    }

    /// Pure deterministic compiler fusing AX raw tree and Vision OCR output into a SoM manifest + lookup table.
    public static func compile(
        appName: String,
        bundleIdentifier: String?,
        windowTitle: String?,
        windowAXFrame: CGRect?,
        rawRoot: AXRawNode?,
        ocrResult: VisionOCRResult,
        display: DisplayBounds,
        policy: PerceptionCompilerPolicy = .default,
        axTimedOutOrUnavailable: Bool = false,
        windowID: CGWindowID? = nil,
        frameHash: UInt64? = nil,
        perceptionError: AeroErrorCode? = nil
    ) -> CompiledPerception {
        let displayAXFrame = CoordinateMapper.displayAXFrame(for: display)
        let effectiveWindowFrame = resolvedWindowFrame(
            windowAXFrame: windowAXFrame ?? rawRoot?.frame,
            displayAXFrame: displayAXFrame
        )
        let visibleViewport = resolvedViewport(
            windowAXFrame: effectiveWindowFrame,
            displayAXFrame: displayAXFrame
        )

        var axCandidates: [Candidate] = []
        var redactedFrames: [CGRect] = []
        if let rawRoot {
            collectAXCandidates(
                from: rawRoot,
                depth: 0,
                viewport: visibleViewport,
                into: &axCandidates,
                redactedFrames: &redactedFrames
            )
        }
        let rawAXCount = axCandidates.count

        var fused = deduplicateAXCandidates(axCandidates, policy: policy)

        let validOCRLines = ocrResult.lines.filter { line in
            let cleaned = cleanLabel(line.text)
            guard !cleaned.isEmpty,
                  !isDecorativeOnly(cleaned),
                  !SensitiveContentFilter.isSensitiveText(line.text),
                  isVisible(line.boundingBoxAX, inside: visibleViewport),
                  !overlapsAnyRedactedFrame(line.boundingBoxAX, redactedFrames: redactedFrames)
            else {
                return false
            }
            return true
        }

        for line in validOCRLines {
            let cleanedText = cleanLabel(line.text)
            guard !cleanedText.isEmpty else { continue }

            if let matchIndex = findMatchingAXIndex(
                forOCRText: cleanedText,
                ocrFrame: line.boundingBoxAX,
                in: fused,
                policy: policy
            ) {
                if fused[matchIndex].label.isEmpty {
                    fused[matchIndex].label = cleanedText
                }
                fused[matchIndex].source = .fused
            } else if fused.count < 450 {
                fused.append(
                    Candidate(
                        kind: .text,
                        label: cleanedText,
                        source: .ocr,
                        axFrame: line.boundingBoxAX
                    )
                )
            }
        }

        // Drop unlabeled micro-controls that could not be enriched by OCR
        let kept = fused.filter { candidate in
            !candidate.label.isEmpty
        }

        let limited = ElementRanker.rank(sortReadingOrder(kept), intent: "") { ($0.layer, $0.enabled, $0.kind != .text, $0.label, $0.value) }

        let elements: [SoMElement] = limited.enumerated().map { index, candidate in
            makeSoMElement(id: index + 1, candidate: candidate, display: display)
        }

        let elementMap = SoMElementMap(elements: elements)
        let manifest = elements.map(\.manifestToken).joined(separator: " | ")
        let estimatedTokens = AXTreeExtractor.estimateTokens(for: manifest)

        var snapshot = CompiledPerception(
            appName: appName,
            bundleIdentifier: bundleIdentifier,
            windowTitle: windowTitle,
            windowAXFrame: effectiveWindowFrame,
            elementMap: elementMap,
            manifest: manifest,
            estimatedTokens: estimatedTokens,
            axNodeCount: rawAXCount,
            ocrLineCount: ocrResult.lines.count,
            fusedElementCount: elements.count,
            ocrElapsedMilliseconds: ocrResult.elapsedMilliseconds,
            axTimedOutOrUnavailable: axTimedOutOrUnavailable,
            windowID: windowID,
            frameHash: frameHash,
            perceptionError: perceptionError ?? (elements.isEmpty ? .perceptionFailed : nil)
        )
        snapshot.pool = elements
        snapshot.pageSize = policy.maxElements
        return snapshot.showing(1)
    }

    /// Lightweight OCR-only SoM map builder used by local closed-loop `scrollUntilText` (zero AX IPC, zero LLM).
    public static func compileOCRScan(
        ocrResult: VisionOCRResult,
        windowAXFrame: CGRect,
        display: DisplayBounds,
        policy: PerceptionCompilerPolicy = .default
    ) -> SoMElementMap {
        let compiled = compile(
            appName: "Active Window",
            bundleIdentifier: nil,
            windowTitle: nil,
            windowAXFrame: windowAXFrame,
            rawRoot: nil,
            ocrResult: ocrResult,
            display: display,
            policy: policy,
            axTimedOutOrUnavailable: false
        )
        return compiled.elementMap
    }

    static func attemptOCR(
        screenPermission: @Sendable () -> Bool = PermissionGate.isScreenRecordingGranted,
        recognize: @Sendable () async throws -> ActiveWindowOCRScan
    ) async -> (scan: ActiveWindowOCRScan?, error: AeroErrorCode?) {
        do {
            return (try await recognize(), nil)
        } catch ScreenCaptureError.blackOrTransparentFrame {
            return (nil, .screenCaptureBlackFrame)
        } catch {
            let reason: AeroErrorCode = screenPermission() ? .perceptionFailed : .tccScreenDenied
            AeroLogger.perception.error("Active-window OCR failed [\(reason.rawValue, privacy: .public)]")
            return (nil, reason)
        }
    }

    /// Captures and compiles the foreground active window in parallel:
    /// isolated `0.15s`-timeout AX extraction + single-frame Apple Vision local OCR.
    public static func compileActiveWindow(
        excludingWindowID: CGWindowID,
        display: DisplayBounds,
        includeOCR: Bool = true,
        policy: PerceptionCompilerPolicy = .default
    ) async -> CompiledPerception {
        let frontInfo = await MainActor.run { () -> (name: String, bundleID: String?, id: CGWindowID?) in
            guard let front = NSWorkspace.shared.frontmostApplication,
                  front.bundleIdentifier != Bundle.main.bundleIdentifier
            else {
                return ("Active Window", nil, nil)
            }
            return (front.localizedName ?? front.bundleIdentifier ?? "Active Window", front.bundleIdentifier, ForegroundWindow.id(pid: front.processIdentifier))
        }

        async let rawAXTask = AXTreeExtractor.captureFocusedWindowRawAsync(
            timeoutSeconds: policy.axTimeoutSeconds
        )
        async let ocrAttemptTask: (scan: ActiveWindowOCRScan?, error: AeroErrorCode?) = {
            guard includeOCR else { return (nil, nil) }
            return await attemptOCR {
                try await VisionOCR.recognizeActiveWindow(
                    excludingWindowID: excludingWindowID,
                    display: display,
                    maxLongEdge: ScreenCapturer.defaultOCRMaxLongEdge,
                    computeFrameHash: true
                )
            }
        }()

        let rawAX = await rawAXTask
        let ocrAttempt = await ocrAttemptTask
        let ocrScan = ocrAttempt.scan
        let perceptionError = ocrAttempt.error

        let appName = rawAX?.appName ?? frontInfo.name
        let bundleID = rawAX?.bundleIdentifier ?? frontInfo.bundleID
        let windowFrame = (rawAX?.windowFrame.isEmpty == false)
            ? rawAX?.windowFrame
            : ocrScan?.windowAXFrame

        ObservedFrame.latest.withLock {
            $0 = ObservedFrame(bundle: bundleID, window: frontInfo.id, hash: ocrScan?.frameHash)
        }
        return compile(
            appName: appName,
            bundleIdentifier: bundleID,
            windowTitle: rawAX?.windowTitle,
            windowAXFrame: windowFrame,
            rawRoot: rawAX?.rawRoot,
            ocrResult: ocrScan?.ocrResult ?? .empty,
            display: display,
            policy: policy,
            axTimedOutOrUnavailable: rawAX == nil,
            windowID: frontInfo.id,
            frameHash: ocrScan?.frameHash,
            perceptionError: perceptionError ?? (includeOCR && ocrScan?.frameHash == nil ? .perceptionFailed : nil)
        )
    }

    /// On-demand low-resolution vision capture invoked ONLY when the model explicitly calls `look(roi?)`.
    public static func look(
        roi: NormalizedRect? = nil,
        excludingWindowID: CGWindowID,
        display: DisplayBounds,
        previousHash: UInt64? = nil,
        maxLongEdge: Int = ScreenCapturer.defaultMaxLongEdge,
        jpegQuality: Double = ScreenCapturer.defaultJPEGQuality
    ) async throws -> ScreenCaptureResult {
        if let roi {
            return try await ScreenCapturer.captureNormalizedROI(
                region: roi,
                excludingWindowID: excludingWindowID,
                display: display,
                previousHash: previousHash,
                maxLongEdge: maxLongEdge,
                jpegQuality: jpegQuality
            )
        }
        return try await ScreenCapturer.captureActiveWindowROI(
            excludingWindowID: excludingWindowID,
            display: display,
            previousHash: previousHash,
            maxLongEdge: maxLongEdge,
            jpegQuality: jpegQuality
        )
    }

    // MARK: - Fusion & Geometry Helpers

    private static func resolvedWindowFrame(windowAXFrame: CGRect?, displayAXFrame: CGRect) -> CGRect {
        if let windowAXFrame, !windowAXFrame.isEmpty {
            return windowAXFrame
        }
        return displayAXFrame
    }

    private static func resolvedViewport(windowAXFrame: CGRect, displayAXFrame: CGRect) -> CGRect {
        let intersection = displayAXFrame.intersection(windowAXFrame)
        if !intersection.isNull && !intersection.isEmpty {
            return intersection
        }
        return displayAXFrame
    }

    private static func collectAXCandidates(
        from node: AXRawNode,
        depth: Int,
        inherited: String = "main",
        viewport: CGRect,
        into result: inout [Candidate],
        redactedFrames: inout [CGRect]
    ) {
        guard depth <= AXTreeExtractor.defaultMaxDepth else { return }
        guard !node.isHidden else { return }

        if SensitiveContentFilter.isSecureNode(node) {
            if node.frame.width > 0, node.frame.height > 0 {
                redactedFrames.append(node.frame)
            }
            return
        }

        let layer = ElementRanker.layer(node.subrole ?? "", parent: ElementRanker.layer(node.role, parent: inherited))
        if result.count < 450, AXTreeExtractor.isInteractiveCandidate(node),
           isVisible(node.frame, inside: viewport)
        {
            let label = cleanLabel(AXTreeExtractor.bestLabel(for: node))
            if !SensitiveContentFilter.isSensitiveText(label) {
                result.append(
                    Candidate(
                        kind: mapAXRoleToKind(node.role),
                        label: label,
                        source: .ax,
                        value: node.value.map { String(cleanLabel($0).prefix(32)) },
                        enabled: node.isEnabled, layer: layer,
                        axFrame: node.frame
                    )
                )
            }
        }

        guard depth < AXTreeExtractor.defaultMaxDepth else { return }
        for child in node.children {
            collectAXCandidates(
                from: child,
                depth: depth + 1, inherited: layer,
                viewport: viewport,
                into: &result,
                redactedFrames: &redactedFrames
            )
        }
    }

    private static func overlapsAnyRedactedFrame(_ rect: CGRect, redactedFrames: [CGRect]) -> Bool {
        guard !redactedFrames.isEmpty else { return false }
        let center = CGPoint(x: rect.midX, y: rect.midY)
        return redactedFrames.contains { frame in
            frame.contains(center) || frame.intersects(rect)
        }
    }

    private static func deduplicateAXCandidates(
        _ candidates: [Candidate],
        policy: PerceptionCompilerPolicy
    ) -> [Candidate] {
        var unique: [Candidate] = []
        unique.reserveCapacity(candidates.count)
        for candidate in candidates {
            let isDuplicate = unique.contains { existing in
                let iou = intersectionOverUnion(existing.axFrame, candidate.axFrame)
                if iou >= 0.80 && labelsOverlapOrMatch(existing.label, candidate.label) {
                    return true
                }
                return false
            }
            if !isDuplicate {
                unique.append(candidate)
            }
        }
        return unique
    }

    private static func findMatchingAXIndex(
        forOCRText ocrText: String,
        ocrFrame: CGRect,
        in candidates: [Candidate],
        policy: PerceptionCompilerPolicy
    ) -> Int? {
        var bestIndex: Int?
        var bestScore: Double = -1

        for (idx, candidate) in candidates.enumerated() where candidate.source != .ocr {
            let iou = intersectionOverUnion(candidate.axFrame, ocrFrame)
            let containment = smallerContainmentRatio(inner: ocrFrame, outer: candidate.axFrame)
            let distance = hypot(candidate.axFrame.midX - ocrFrame.midX, candidate.axFrame.midY - ocrFrame.midY)

            if candidate.label.isEmpty {
                if containment >= policy.containmentDeduplicationThreshold || iou >= policy.iouDeduplicationThreshold {
                    let score = containment + iou
                    if score > bestScore {
                        bestScore = score
                        bestIndex = idx
                    }
                }
                continue
            }

            let textMatches = labelsOverlapOrMatch(candidate.label, ocrText)
            let strongSpatialMatch = iou >= policy.iouDeduplicationThreshold
                || (containment >= policy.containmentDeduplicationThreshold && textMatches)
                || (distance <= policy.centerDistanceDeduplicationPx && textMatches)

            if strongSpatialMatch {
                let score = (textMatches ? 2.0 : 0.0) + iou + containment
                if score > bestScore {
                    bestScore = score
                    bestIndex = idx
                }
            }
        }

        return bestIndex
    }

    private static func mapAXRoleToKind(_ role: String) -> SoMElementKind {
        switch role {
        case "AXButton", "AXPopUpButton", "AXMenuButton", "AXRadioButton", "AXDisclosureTriangle":
            return .btn
        case "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox":
            return .input
        case "AXLink":
            return .link
        case "AXTab", "AXTabGroup":
            return .tab
        case "AXMenuItem", "AXMenuBarItem":
            return .menu
        case "AXCheckBox", "AXSwitch":
            return .check
        default:
            return .item
        }
    }

    private static func makeSoMElement(
        id: Int,
        candidate: Candidate,
        display: DisplayBounds
    ) -> SoMElement {
        let axCenter = CGPoint(x: candidate.axFrame.midX, y: candidate.axFrame.midY)
        let normCenter = CoordinateMapper.axToNormalized(axCenter, on: display)
        let tl = CoordinateMapper.axToNormalized(
            CGPoint(x: candidate.axFrame.minX, y: candidate.axFrame.minY),
            on: display
        )
        let br = CoordinateMapper.axToNormalized(
            CGPoint(x: candidate.axFrame.maxX, y: candidate.axFrame.maxY),
            on: display
        )
        let normFrame = NormalizedRect(
            x: tl.x,
            y: tl.y,
            width: max(0, br.x - tl.x),
            height: max(0, br.y - tl.y)
        ).clamped()

        var element = SoMElement(
            id: id,
            kind: candidate.kind,
            label: candidate.label,
            source: candidate.source,
            axFrame: candidate.axFrame,
            axCenter: axCenter,
            normalizedFrame: normFrame,
            normalizedCenter: normCenter
        )
        element.value = candidate.value
        element.enabled = candidate.enabled
        element.layer = candidate.layer
        return element
    }

    private static func sortReadingOrder(_ candidates: [Candidate]) -> [Candidate] {
        candidates.sorted { lhs, rhs in
            let lhsRow = Int((lhs.axFrame.midY / rowQuantizationPx).rounded())
            let rhsRow = Int((rhs.axFrame.midY / rowQuantizationPx).rounded())
            if lhsRow != rhsRow {
                return lhsRow < rhsRow
            }
            if lhs.axFrame.midX != rhs.axFrame.midX {
                return lhs.axFrame.midX < rhs.axFrame.midX
            }
            return lhs.axFrame.midY < rhs.axFrame.midY
        }
    }

    private static func isVisible(_ frame: CGRect, inside viewport: CGRect) -> Bool {
        guard frame.width.isFinite, frame.height.isFinite, frame.width >= 2, frame.height >= 2 else {
            return false
        }
        let intersection = viewport.intersection(frame)
        guard !intersection.isNull, !intersection.isEmpty else {
            return false
        }
        let area = frame.width * frame.height
        let visibleArea = intersection.width * intersection.height
        return (visibleArea / area) >= 0.25
    }

    private static func intersectionOverUnion(_ a: CGRect, _ b: CGRect) -> Double {
        let inter = a.intersection(b)
        guard !inter.isNull, !inter.isEmpty else { return 0 }
        let interArea = Double(inter.width * inter.height)
        let unionArea = Double(a.width * a.height + b.width * b.height) - interArea
        guard unionArea > 0 else { return 0 }
        return interArea / unionArea
    }

    private static func smallerContainmentRatio(inner: CGRect, outer: CGRect) -> Double {
        let inter = inner.intersection(outer)
        guard !inter.isNull, !inter.isEmpty else { return 0 }
        let smallerArea = Double(min(inner.width * inner.height, outer.width * outer.height))
        guard smallerArea > 0 else { return 0 }
        return Double(inter.width * inter.height) / smallerArea
    }

    private static func labelsOverlapOrMatch(_ lhs: String, _ rhs: String) -> Bool {
        guard !lhs.isEmpty, !rhs.isEmpty else { return false }
        return SoMElementMap.fuzzyMatches(text: lhs, query: rhs)
            || SoMElementMap.fuzzyMatches(text: rhs, query: lhs)
    }

    private static func isDecorativeOnly(_ text: String) -> Bool {
        !text.unicodeScalars.contains { scalar in
            CharacterSet.alphanumerics.contains(scalar)
                || (0x4E00...0x9FFF).contains(scalar.value)
                || (0x3400...0x4DBF).contains(scalar.value)
                || (0x3040...0x30FF).contains(scalar.value)
                || (0xAC00...0xD7AF).contains(scalar.value)
        }
    }

    private static func cleanLabel(_ raw: String) -> String {
        let trimmed = raw
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxLabelLength else { return trimmed }
        return String(trimmed.prefix(maxLabelLength - 1)) + "…"
    }
}
