import CoreGraphics
import Testing
@testable import AeroClick

@Suite("CoordinateMapper")
struct CoordinateMapperTests {
    private let primaryDisplay = DisplayBounds(
        frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
        visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 863),
        primaryScreenHeight: 900,
        safeTopInset: 37
    )

    private let leftSecondaryDisplay = DisplayBounds(
        frame: CGRect(x: -1920, y: -180, width: 1920, height: 1080),
        visibleFrame: CGRect(x: -1920, y: -180, width: 1920, height: 1055),
        primaryScreenHeight: 900,
        safeTopInset: 0
    )

    private let upperSecondaryDisplay = DisplayBounds(
        frame: CGRect(x: 0, y: 900, width: 1920, height: 1080),
        visibleFrame: CGRect(x: 0, y: 900, width: 1920, height: 1055),
        primaryScreenHeight: 900,
        safeTopInset: 0
    )

    @Test("Primary display corners and center map across AX, AppKit, and OverlayLocal")
    func primaryDisplayCornersAndCenterMapping() {
        let topLeft = NormalizedPoint(x: 0, y: 0)
        #expect(CoordinateMapper.normalizedToAX(topLeft, on: primaryDisplay) == CGPoint(x: 0, y: 0))
        #expect(CoordinateMapper.normalizedToAppKit(topLeft, on: primaryDisplay) == CGPoint(x: 0, y: 900))
        #expect(CoordinateMapper.normalizedToOverlayLocal(topLeft, on: primaryDisplay) == CGPoint(x: 0, y: 0))

        let bottomRight = NormalizedPoint(x: 1000, y: 1000)
        #expect(CoordinateMapper.normalizedToAX(bottomRight, on: primaryDisplay) == CGPoint(x: 1440, y: 900))
        #expect(CoordinateMapper.normalizedToAppKit(bottomRight, on: primaryDisplay) == CGPoint(x: 1440, y: 0))
        #expect(CoordinateMapper.normalizedToOverlayLocal(bottomRight, on: primaryDisplay) == CGPoint(x: 1440, y: 900))

        let center = NormalizedPoint(x: 500, y: 500)
        #expect(CoordinateMapper.normalizedToAX(center, on: primaryDisplay) == CGPoint(x: 720, y: 450))
        #expect(CoordinateMapper.normalizedToAppKit(center, on: primaryDisplay) == CGPoint(x: 720, y: 450))
    }

    @Test("Left secondary monitor with negative coordinates round-trips cleanly")
    func leftNegativeSecondaryMonitorRoundTrip() {
        let point = NormalizedPoint(x: 500, y: 250)
        let axPoint = CoordinateMapper.normalizedToAX(point, on: leftSecondaryDisplay)
        #expect(abs(axPoint.x - (-960)) < 0.001)
        #expect(abs(axPoint.y - 270) < 0.001)

        let appKitPoint = CoordinateMapper.normalizedToAppKit(point, on: leftSecondaryDisplay)
        #expect(abs(appKitPoint.x - (-960)) < 0.001)
        #expect(abs(appKitPoint.y - 630) < 0.001)

        let convertedAppKit = CoordinateMapper.axToAppKit(axPoint, primaryScreenHeight: 900)
        #expect(abs(convertedAppKit.x - appKitPoint.x) < 0.001)
        #expect(abs(convertedAppKit.y - appKitPoint.y) < 0.001)

        let convertedAX = CoordinateMapper.appKitToAX(appKitPoint, primaryScreenHeight: 900)
        #expect(abs(convertedAX.x - axPoint.x) < 0.001)
        #expect(abs(convertedAX.y - axPoint.y) < 0.001)

        let roundTripped = CoordinateMapper.axToNormalized(axPoint, on: leftSecondaryDisplay)
        #expect(abs(roundTripped.x - 500) < 0.001)
        #expect(abs(roundTripped.y - 250) < 0.001)
    }

    @Test("Upper secondary monitor maps negative AX Y and positive AppKit Y")
    func upperSecondaryMonitorMapping() {
        let topLeft = NormalizedPoint(x: 0, y: 0)
        let axTopLeft = CoordinateMapper.normalizedToAX(topLeft, on: upperSecondaryDisplay)
        #expect(abs(axTopLeft.x - 0) < 0.001)
        #expect(abs(axTopLeft.y - (-1080)) < 0.001)

        let appKitTopLeft = CoordinateMapper.normalizedToAppKit(topLeft, on: upperSecondaryDisplay)
        #expect(abs(appKitTopLeft.x - 0) < 0.001)
        #expect(abs(appKitTopLeft.y - 1980) < 0.001)
    }

    @Test("Out-of-range and non-finite normalized coordinates clamp safely")
    func outOfRangeAndNonFiniteCoordinatesAreClampedSafely() {
        let outOfRange = NormalizedPoint(x: -50, y: 1200)
        let axPoint = CoordinateMapper.normalizedToAX(outOfRange, on: primaryDisplay)
        #expect(axPoint == CGPoint(x: 0, y: 900))

        let nanPoint = NormalizedPoint(x: .nan, y: .infinity)
        #expect(nanPoint.clamped() == NormalizedPoint(x: 0, y: 0))
    }

    @Test("Notch safe-area clamping keeps subtitles below safeTopInset")
    func notchSafeAreaClampingKeepsSubtitleBelowNotch() {
        let nearTop = CGPoint(x: 720, y: 10)
        let clamped = CoordinateMapper.clampToSafeOverlayLocal(nearTop, on: primaryDisplay, margin: 12)
        #expect(abs(clamped.x - 720) < 0.001)
        #expect(abs(clamped.y - 49) < 0.001)
    }

    @Test("Normalized rects convert accurately to AX and OverlayLocal frames")
    func normalizedRectToAXAndOverlayLocal() {
        let rect = NormalizedRect(x: 100, y: 200, width: 300, height: 400)
        let axRect = CoordinateMapper.normalizedRectToAX(rect, on: leftSecondaryDisplay)
        #expect(abs(axRect.origin.x - (-1728)) < 0.001)
        #expect(abs(axRect.origin.y - 216) < 0.001)
        #expect(abs(axRect.width - 576) < 0.001)
        #expect(abs(axRect.height - 432) < 0.001)

        let localRect = CoordinateMapper.normalizedRectToOverlayLocal(rect, on: primaryDisplay)
        #expect(abs(localRect.origin.x - 144) < 0.001)
        #expect(abs(localRect.origin.y - 180) < 0.001)
        #expect(abs(localRect.width - 432) < 0.001)
        #expect(abs(localRect.height - 360) < 0.001)
    }

    @Test("Zero-size display avoids division by zero")
    func zeroSizeDisplayReturnsSafeZeroOrigin() {
        let degenerate = DisplayBounds(
            frame: .zero,
            visibleFrame: .zero,
            primaryScreenHeight: 0,
            safeTopInset: 0
        )
        let normalized = CoordinateMapper.axToNormalized(CGPoint(x: 100, y: 200), on: degenerate)
        #expect(normalized == NormalizedPoint(x: 0, y: 0))
    }
}
