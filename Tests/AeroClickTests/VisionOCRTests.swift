import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import AeroClick

@Suite("VisionOCR")
struct VisionOCRTests {
    private let display = DisplayBounds(
        frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
        visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 863),
        primaryScreenHeight: 900,
        safeTopInset: 37
    )

    @Test("Supports zh-Hans, zh-Hant, en-US, and ja-JP recognition languages")
    func supportsExpectedLanguages() {
        #expect(VisionOCR.supportedLanguages == ["zh-Hans", "zh-Hant", "en-US", "ja-JP"])
    }

    @Test("Converts Vision bottom-left normalized bounding boxes to exact AX top-left coordinates")
    func convertsVisionBoxToAXRect() {
        let windowAXFrame = CGRect(x: 100, y: 50, width: 1000, height: 500)
        // Vision top-left box: x=0.1, y=0.8 (bottom-left), w=0.2, h=0.1 -> maxY=0.9 -> AX top=0.1
        let visionBox = CGRect(x: 0.1, y: 0.8, width: 0.2, height: 0.1)

        let axRect = VisionOCR.visionBoxToAXRect(visionBox, sourceAXFrame: windowAXFrame)
        #expect(abs(axRect.minX - 200) < 0.001)
        #expect(abs(axRect.minY - 100) < 0.001)
        #expect(abs(axRect.width - 200) < 0.001)
        #expect(abs(axRect.height - 50) < 0.001)
    }

    @Test("Recognizes rendered text accurately via Apple Vision and maps bounds into AX frame")
    func recognizesRenderedTextImage() throws {
        let image = try makeTextCGImage(text: "HELLO SEND", width: 640, height: 180)
        let sourceAXFrame = CGRect(x: 100, y: 200, width: 640, height: 180)

        let result = try VisionOCR.recognize(
            in: image,
            sourceAXFrame: sourceAXFrame,
            display: display
        )

        #expect(result.imagePixelWidth == 640)
        #expect(result.imagePixelHeight == 180)
        #expect(result.elapsedMilliseconds >= 0)
        let combined = result.lines.map(\.text).joined(separator: " ").uppercased()
        #expect(combined.contains("HELLO") || combined.contains("SEND"))
        if let first = result.lines.first {
            #expect(first.boundingBoxAX.minX >= sourceAXFrame.minX - 1)
            #expect(first.boundingBoxAX.maxX <= sourceAXFrame.maxX + 1)
            #expect(first.boundingBoxAX.minY >= sourceAXFrame.minY - 1)
            #expect(first.boundingBoxAX.maxY <= sourceAXFrame.maxY + 1)
        }
    }

    private func makeTextCGImage(text: String, width: Int, height: Int) throws -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw NSError(domain: "VisionOCRTests", code: 1)
        }

        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let graphicsContext = NSGraphicsContext(cgContext: context, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphicsContext
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 64, weight: .bold),
            .foregroundColor: NSColor.black,
        ]
        let nsText = NSString(string: text)
        nsText.draw(at: NSPoint(x: 60, y: 52), withAttributes: attrs)
        NSGraphicsContext.restoreGraphicsState()

        guard let cgImage = context.makeImage() else {
            throw NSError(domain: "VisionOCRTests", code: 2)
        }
        return cgImage
    }
}
