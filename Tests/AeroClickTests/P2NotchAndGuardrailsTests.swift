import AppKit
import CoreGraphics
import Foundation
import SwiftUI
import Testing
@testable import AeroClick

@MainActor
private final class SpyCapsuleWindow: NotchCapsuleWindowControlling {
    var frame: CGRect = .zero
    var level: NSWindow.Level = .statusBar
    var hidesOnDeactivate: Bool = false
    var canBecomeKey: Bool = false
    var isFloatingPanel: Bool = true
    var orderFrontCalls = 0
    var orderOutCalls = 0

    func setFrame(_ frameRect: CGRect, display flag: Bool) {
        frame = frameRect
    }

    func orderFrontRegardless() {
        orderFrontCalls += 1
    }

    func orderOut(_ sender: Any?) {
        orderOutCalls += 1
    }
}

@MainActor
private final class MockMouseLocationProvider: MouseLocationProviding {
    var location: CGPoint?

    init(initial: CGPoint?) {
        self.location = initial
    }

    func currentMouseAXLocation() -> CGPoint? {
        location
    }
}

@MainActor
private final class P2MockOverlaySink: OverlayActionSink {
    func point(to localPoint: CGPoint, on display: DisplayBounds) {}
    func showBox(_ localRect: CGRect, label: String?) {}
    func showArrow(from start: CGPoint, to end: CGPoint) {}
    func showCaption(_ text: String, anchor: CGPoint, on display: DisplayBounds) {}
}

private final class P2MockInputDriver: SystemInputDriver, @unchecked Sendable {
    var clicks: [CGPoint] = []
    var scrolls: Int = 0
    var onAfterClick: (@MainActor (CGPoint) -> Void)?
    var onAfterSleep: (@MainActor () -> Void)?

    func click(at axPoint: CGPoint, button: MouseButton) throws {
        clicks.append(axPoint)
        if let onAfterClick {
            MainActor.assumeIsolated { onAfterClick(axPoint) }
        }
    }

    func doubleClick(at axPoint: CGPoint) throws {
        clicks.append(axPoint)
    }

    func typeText(_ text: String) throws {}
    func hotkey(key: String, modifiers: [KeyModifier]) throws {}
    func scroll(at axPoint: CGPoint?, deltaX: Int32, deltaY: Int32) throws {
        scrolls += 1
    }

    func sleep(milliseconds: Int) async {
        if let onAfterSleep {
            await MainActor.run { onAfterSleep() }
        }
    }
}

private final class P2MockOCRScanner: LocalOCRScanner, @unchecked Sendable {
    var scans = 0
    func scanActiveWindowOCR() async throws -> LocalOCRScanSnapshot {
        scans += 1
        return LocalOCRScanSnapshot(elementMap: .empty, frameHash: UInt64(scans), ocrElapsedMilliseconds: 1.0)
    }
}

@Suite("P2 Notch Capsule & Safety Guardrails")
struct P2NotchAndGuardrailsTests {
    private let sampleDisplay = DisplayBounds(
        frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
        visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 945),
        primaryScreenHeight: 982,
        safeTopInset: 37
    )

    // MARK: - 1. Independent Notch Capsule Panel & Geometry

    @Test("NotchCapsulePanel enforces non-activating .statusBar configuration and acceptsFirstMouse")
    @MainActor
    func notchPanelConfigurationAndFirstMouse() {
        let panel = NotchCapsulePanel(contentRect: CGRect(x: 0, y: 0, width: 220, height: 36))
        #expect(panel.level == .statusBar)
        #expect(panel.hidesOnDeactivate == false)
        #expect(panel.canBecomeKey == false)
        #expect(panel.canBecomeMain == false)
        #expect(panel.isFloatingPanel == true)
        #expect(panel.becomesKeyOnlyIfNeeded == true)
        #expect(panel.isMovable == false)
        #expect(panel.styleMask.contains(.nonactivatingPanel))
        #expect(panel.styleMask.contains(.borderless))
        #expect(panel.collectionBehavior.contains(.canJoinAllSpaces))
        #expect(panel.collectionBehavior.contains(.stationary))
        #expect(panel.collectionBehavior.contains(.fullScreenAuxiliary))
        #expect(panel.collectionBehavior.contains(.ignoresCycle))

        let hosting = NotchCapsuleHostingView(rootView: EmptyView())
        #expect(hosting.acceptsFirstMouse(for: nil) == true)
    }

    @Test("NotchCapsuleGeometry centers under MacBook notch, falls back cleanly in clamshell and auto-hide menu bar")
    func notchGeometryCalculations() {
        let builtinNotch = NotchDisplayMetrics(
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 945),
            safeTopInset: 37,
            auxiliaryTopLeftWidth: 656,
            auxiliaryTopRightWidth: 656,
            isBuiltin: true
        )
        let external = NotchDisplayMetrics(
            frame: CGRect(x: 1512, y: 0, width: 2560, height: 1440),
            visibleFrame: CGRect(x: 1512, y: 0, width: 2560, height: 1415),
            safeTopInset: 0,
            isBuiltin: false
        )

        // Built-in display preferred over external
        let preferred = NotchCapsuleGeometry.selectPreferredDisplay(from: [external, builtinNotch], mainDisplayFrame: external.frame)
        #expect(preferred == builtinNotch)

        let capsuleSize = CGSize(width: 220, height: 36)
        let notchFrame = NotchCapsuleGeometry.computeCapsuleFrame(size: capsuleSize, on: builtinNotch)
        // Centered at 656 + (1512 - 656 - 656)/2 = 756 -> originX = 756 - 110 = 646
        #expect(notchFrame.minX == 646)
        // Below notch: 982 - 37 - 6 - 36 = 903
        #expect(notchFrame.minY == 903)

        // Clamshell mode (only external display)
        let clamshellPreferred = NotchCapsuleGeometry.selectPreferredDisplay(from: [external], mainDisplayFrame: external.frame)
        #expect(clamshellPreferred == external)

        // Auto-hidden menu bar on non-notch screen drops below system thickness
        let autoHideExternal = NotchDisplayMetrics(
            frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            safeTopInset: 0,
            isBuiltin: false,
            menuBarThickness: 24
        )
        let autoHideFrame = NotchCapsuleGeometry.computeCapsuleFrame(size: capsuleSize, on: autoHideExternal)
        #expect(autoHideFrame.maxY == 1080 - 24 - NotchCapsuleGeometry.verticalGapBelowNotch)
    }

    @Test("NotchCapsuleController starts ordered out, auto-dismisses to orderOut, and triggers emergency stop on click")
    @MainActor
    func notchCapsuleLifecycleAndEmergencyStop() async {
        let spy = SpyCapsuleWindow()
        let metrics = NotchDisplayMetrics(
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 945),
            safeTopInset: 37,
            auxiliaryTopLeftWidth: 656,
            auxiliaryTopRightWidth: 656,
            isBuiltin: true
        )
        let controller = NotchCapsuleController(
            state: NotchCapsuleState(),
            panel: spy,
            metricsProvider: { metrics }
        )

        #expect(!controller.isVisible)
        #expect(spy.orderOutCalls == 1)

        var stopClicks = 0
        controller.onEmergencyStopRequested = { stopClicks += 1 }

        // Pinned status: clicking capsule triggers emergency stop
        controller.showStatus("🎙️ 聆听中", durationSeconds: nil)
        #expect(controller.isVisible)
        #expect(spy.orderFrontCalls == 1)
        #expect(controller.state.isPinned)
        controller.handleCapsuleClicked()
        #expect(stopClicks == 1)

        // Transient status auto-dismisses and orders out
        controller.showStatus("✓ 已执行", durationSeconds: 0.04)
        // Allow the MainActor dismissal task to start and resume under CI load.
        let deadline = ContinuousClock.now + .seconds(5)
        while controller.isVisible && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(!controller.isVisible)
        #expect(spy.orderOutCalls >= 2)
    }

    // MARK: - 2. Guardrail #1: SCContentFilter Self-Exclusion

    @Test("SelfWindowExclusionResolver excludes AeroClick application first and falls back to own PID windows")
    func selfWindowExclusionResolution() {
        let apps = [
            CaptureAppDescriptor(processID: 100, bundleIdentifier: "com.apple.Safari"),
            CaptureAppDescriptor(processID: 4242, bundleIdentifier: "com.local.aeroclick"),
        ]
        let windows = [
            CaptureWindowDescriptor(windowID: 10, owningProcessID: 100),
            CaptureWindowDescriptor(windowID: 20, owningProcessID: 4242),
            CaptureWindowDescriptor(windowID: 21, owningProcessID: 4242),
        ]

        let primary = SelfWindowExclusionResolver.resolve(
            applications: apps,
            windows: windows,
            ownPID: 4242,
            ownBundleIdentifier: "com.local.aeroclick",
            explicitExcludedWindowID: 20
        )
        #expect(primary == .excludeApplications(processIDs: [4242]))

        // Fallback when SCShareableContent has no matching SCRunningApplication entry
        let fallback = SelfWindowExclusionResolver.resolve(
            applications: [CaptureAppDescriptor(processID: 100, bundleIdentifier: "com.apple.Safari")],
            windows: windows,
            ownPID: 4242,
            ownBundleIdentifier: "com.local.aeroclick",
            explicitExcludedWindowID: 99
        )
        #expect(fallback == .excludeWindows(windowIDs: [20, 21]))
    }

    // MARK: - 3. Guardrail #2: AXSecureTextField Redaction

    @Test("AXTreeExtractor collects visible AXSecureTextField frames and SensitiveRegionRedactor masks them black")
    func secureTextFieldCollectionAndRedaction() throws {
        let root = AXRawNode(
            role: "AXWindow",
            frame: CGRect(x: 0, y: 0, width: 200, height: 100),
            children: [
                AXRawNode(role: "AXTextField", frame: CGRect(x: 10, y: 10, width: 80, height: 20)),
                AXRawNode(role: "AXSecureTextField", frame: CGRect(x: 100, y: 20, width: 60, height: 20)),
                AXRawNode(role: "AXSecureTextField", frame: CGRect(x: 10, y: 60, width: 50, height: 20), isHidden: true),
            ]
        )

        let secureFrames = AXTreeExtractor.collectSecureTextFieldFrames(from: root)
        #expect(secureFrames == [CGRect(x: 100, y: 20, width: 60, height: 20)])

        // Create a solid bright-white 200x100 image
        let whiteImage = try makeSolidImage(width: 200, height: 100, r: 240, g: 240, b: 240, a: 255)
        let capturedAXRect = CGRect(x: 0, y: 0, width: 200, height: 100)

        let redacted = SensitiveRegionRedactor.redact(
            whiteImage,
            capturedAXRect: capturedAXRect,
            sensitiveAXRects: secureFrames
        )

        // Pixel inside secure text field (x=130, yTop=30 -> inside [100..160, 20..40]) must be black
        let inside = try samplePixel(redacted, x: 130, yFromTop: 30)
        #expect(inside.r == 0 && inside.g == 0 && inside.b == 0 && inside.a == 255)

        // Pixel outside secure text field (x=20, yTop=20) must remain white
        let outside = try samplePixel(redacted, x: 20, yFromTop: 20)
        #expect(outside.r >= 230 && outside.g >= 230 && outside.b >= 230)

        // Non-overlapping secure rect returns image untouched
        let untouched = SensitiveRegionRedactor.redact(
            whiteImage,
            capturedAXRect: capturedAXRect,
            sensitiveAXRects: [CGRect(x: 500, y: 500, width: 50, height: 20)]
        )
        let sampleUntouched = try samplePixel(untouched, x: 130, yFromTop: 30)
        #expect(sampleUntouched.r >= 230)
    }

    // MARK: - 4. Guardrail #3: > 120pt Mouse Movement Pauses Automation

    @Test("ActionExecutor pauses automation when user moves mouse > 120pt and ignores small jitter <= 120pt")
    @MainActor
    func mouseMovementGuardPausesAbove120pt() async throws {
        // Case 1: Movement <= 120pt continues normally
        let smallMoveMouse = MockMouseLocationProvider(initial: CGPoint(x: 200, y: 200))
        let driver1 = P2MockInputDriver()
        driver1.onAfterClick = { clickedPoint in
            // Programmatic click moves cursor to clickedPoint, plus 120pt jitter (<= 120pt)
            smallMoveMouse.location = CGPoint(x: clickedPoint.x + 120, y: clickedPoint.y)
        }
        let executor1 = ActionExecutor(
            overlay: P2MockOverlaySink(),
            inputDriver: driver1,
            mouseLocationProvider: smallMoveMouse
        )
        var sm1 = AssistantStateMachine(phase: .idle, safetyMode: .execute)
        let outcome1 = try await executor1.execute(
            [
                .click(at: NormalizedPoint(x: 300, y: 300), button: .left),
                .click(at: NormalizedPoint(x: 500, y: 500), button: .left),
            ],
            on: sampleDisplay,
            stateMachine: &sm1
        )
        #expect(outcome1 == .completed(executedCount: 2, downgradedCount: 0))
        #expect(driver1.clicks.count == 2)

        // Case 2: Physical user mouse movement > 120pt between actions pauses immediately
        let largeMoveMouse = MockMouseLocationProvider(initial: CGPoint(x: 200, y: 200))
        let driver2 = P2MockInputDriver()
        driver2.onAfterClick = { clickedPoint in
            // User yanks mouse 121pt away right after first click
            largeMoveMouse.location = CGPoint(x: clickedPoint.x + 121, y: clickedPoint.y)
        }
        let executor2 = ActionExecutor(
            overlay: P2MockOverlaySink(),
            inputDriver: driver2,
            mouseLocationProvider: largeMoveMouse
        )
        var sm2 = AssistantStateMachine(phase: .idle, safetyMode: .execute)
        let outcome2 = try await executor2.execute(
            [
                .click(at: NormalizedPoint(x: 300, y: 300), button: .left),
                .click(at: NormalizedPoint(x: 500, y: 500), button: .left),
            ],
            on: sampleDisplay,
            stateMachine: &sm2
        )
        if case let .pausedByUserMouseMovement(executedCount, remaining, distance) = outcome2 {
            #expect(executedCount == 1)
            #expect(remaining.count == 1)
            #expect(distance > 120.0)
            #expect(sm2.phase == .idle)
            #expect(driver2.clicks.count == 1)
        } else {
            Issue.record("Expected .pausedByUserMouseMovement, got \(outcome2)")
        }
    }

    @Test("scrollUntilText aborts with .userMouseMoved when user moves cursor > 120pt during settle")
    @MainActor
    func scrollUntilTextAbortsOnUserMouseMovement() async throws {
        let mouse = MockMouseLocationProvider(initial: CGPoint(x: 400, y: 400))
        let driver = P2MockInputDriver()
        driver.onAfterSleep = {
            mouse.location = CGPoint(x: 550, y: 400) // +150pt > 120pt
        }
        let scanner = P2MockOCRScanner()
        let executor = ActionExecutor(
            overlay: P2MockOverlaySink(),
            inputDriver: driver,
            ocrScanner: scanner,
            mouseLocationProvider: mouse
        )
        var sm = AssistantStateMachine(phase: .idle, safetyMode: .execute)

        let outcome = try await executor.scrollUntilText(
            predicate: { $0.contains("Target") },
            maxSteps: 4,
            settleMilliseconds: 10,
            on: sampleDisplay,
            stateMachine: &sm
        )

        if case let .notFound(stepsPerformed, stoppedReason, _) = outcome {
            #expect(stepsPerformed == 1)
            #expect(stoppedReason == .userMouseMoved)
            #expect(scanner.scans == 0)
            #expect(sm.phase == .idle)
        } else {
            Issue.record("Expected .notFound(.userMouseMoved), got \(outcome)")
        }
    }

    // MARK: - Helpers

    private func makeSolidImage(
        width: Int,
        height: Int,
        r: UInt8,
        g: UInt8,
        b: UInt8,
        a: UInt8
    ) throws -> CGImage {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for i in 0..<(width * height) {
            bytes[i * 4] = r
            bytes[i * 4 + 1] = g
            bytes[i * 4 + 2] = b
            bytes[i * 4 + 3] = a
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let image = ctx.makeImage() else {
            throw ScreenCaptureError.scalingFailed
        }
        return image
    }

    private func samplePixel(
        _ image: CGImage,
        x: Int,
        yFromTop: Int
    ) throws -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &bytes,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: image.width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw ScreenCaptureError.scalingFailed
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let offset = (yFromTop * image.width + x) * 4
        return (bytes[offset], bytes[offset + 1], bytes[offset + 2], bytes[offset + 3])
    }
}
