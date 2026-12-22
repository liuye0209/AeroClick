import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import AeroClick

@Suite("ImageHasher & ScreenCapturer")
struct ScreenCapturerTests {
    private func makeTestImage(
        width: Int,
        height: Int,
        pixelValue: (Int, Int) -> UInt8
    ) -> CGImage {
        var bytes = [UInt8](repeating: 0, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                bytes[y * width + x] = pixelValue(x, y)
            }
        }
        let colorSpace = CGColorSpaceCreateDeviceGray()
        let context = CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        )!
        return context.makeImage()!
    }

    @Test("Identical and minimally perturbed images yield Hamming distance <= 4 and mark unchanged")
    func dHashIdenticalAndSlightlyPerturbedImages() {
        let gradientA = makeTestImage(width: 64, height: 64) { x, y in
            UInt8((x * 3 + y) % 256)
        }
        let gradientB = makeTestImage(width: 64, height: 64) { x, y in
            // Tiny single-pixel noise should not change dHash beyond threshold
            let base = (x * 3 + y) % 256
            return UInt8(x == 0 && y == 0 ? min(255, base + 2) : base)
        }

        let hashA = ImageHasher.dHash(of: gradientA)
        let hashB = ImageHasher.dHash(of: gradientB)

        #expect(hashA != nil)
        #expect(hashB != nil)
        if let hashA, let hashB {
            #expect(ImageHasher.hammingDistance(hashA, hashB) <= 4)
            #expect(ImageHasher.isUnchanged(hashA, hashB))
        }
    }

    @Test("Visually opposite gradients exceed Hamming distance threshold")
    func dHashOppositeImagesDifferStrongly() {
        let leftToRight = makeTestImage(width: 64, height: 64) { x, _ in
            UInt8((x * 255) / 63)
        }
        let rightToLeft = makeTestImage(width: 64, height: 64) { x, _ in
            UInt8(((63 - x) * 255) / 63)
        }

        let hashA = ImageHasher.dHash(of: leftToRight)
        let hashB = ImageHasher.dHash(of: rightToLeft)

        #expect(hashA != nil)
        #expect(hashB != nil)
        if let hashA, let hashB {
            #expect(ImageHasher.hammingDistance(hashA, hashB) > 4)
            #expect(!ImageHasher.isUnchanged(hashA, hashB))
        }
    }

    @Test("Hamming distance boundary at threshold 4 vs 5")
    func hammingDistanceBoundary() {
        let base: UInt64 = 0b0000_0000
        let fourBitsFlipped: UInt64 = 0b0000_1111
        let fiveBitsFlipped: UInt64 = 0b0001_1111

        #expect(ImageHasher.hammingDistance(base, fourBitsFlipped) == 4)
        #expect(ImageHasher.isUnchanged(base, fourBitsFlipped))

        #expect(ImageHasher.hammingDistance(base, fiveBitsFlipped) == 5)
        #expect(!ImageHasher.isUnchanged(base, fiveBitsFlipped))
    }

    @Test("Scales images so long edge <= 1024 without upscaling small frames")
    func scalesDownToMaxLongEdgeOnlyWhenNeeded() {
        let landscape = ScreenCapturer.scaledDimensions(width: 2880, height: 1800, maxLongEdge: 1024)
        #expect(landscape.width == 1024)
        #expect(landscape.height == 640)

        let portrait = ScreenCapturer.scaledDimensions(width: 900, height: 1800, maxLongEdge: 1024)
        #expect(portrait.width == 512)
        #expect(portrait.height == 1024)

        let alreadySmall = ScreenCapturer.scaledDimensions(width: 640, height: 480, maxLongEdge: 1024)
        #expect(alreadySmall.width == 640)
        #expect(alreadySmall.height == 480)

        let zeroInput = ScreenCapturer.scaledDimensions(width: 0, height: 100, maxLongEdge: 1024)
        #expect(zeroInput.width == 0 && zeroInput.height == 0)
    }

    @Test("Computes display-local ROI clamped to display bounds and falls back to full display when off-screen")
    func computesDisplayLocalROI() {
        let displayAX = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        let windowAX = CGRect(x: -1500, y: 100, width: 1000, height: 600)
        let roi = ScreenCapturer.computeDisplayLocalROI(windowAXFrame: windowAX, displayAXFrame: displayAX)
        #expect(roi == CGRect(x: 420, y: 100, width: 1000, height: 600))

        let offScreenWindow = CGRect(x: 500, y: 500, width: 400, height: 300)
        let fallback = ScreenCapturer.computeDisplayLocalROI(windowAXFrame: offScreenWindow, displayAXFrame: displayAX)
        #expect(fallback == CGRect(x: 0, y: 0, width: 1920, height: 1080))
    }

    @Test("Processes captured CGImage into <=1024px JPEG and marks unchanged on duplicate hash")
    func processesCaptureAndDeduplicatesWithDHash() throws {
        let largeImage = makeTestImage(width: 2048, height: 1024) { (x: Int, y: Int) -> UInt8 in
            let xPart: Int = (x / 8) * 7
            let yPart: Int = (y / 8) * 3
            return UInt8((xPart + yPart) % 256)
        }

        let first = try ScreenCapturer.processCapturedImage(
            largeImage,
            previousHash: nil,
            maxLongEdge: 1024,
            jpegQuality: 0.7
        )

        #expect(!first.unchanged)
        #expect(first.pixelWidth == 1024)
        #expect(first.pixelHeight == 512)
        #expect(first.jpegData != nil)
        if let jpeg = first.jpegData {
            // JPEG magic bytes FF D8
            #expect(jpeg.count > 100)
            #expect(jpeg[0] == 0xFF && jpeg[1] == 0xD8)
        }

        let second = try ScreenCapturer.processCapturedImage(
            largeImage,
            previousHash: first.dHash,
            maxLongEdge: 1024,
            jpegQuality: 0.7
        )

        #expect(second.unchanged)
        #expect(second.jpegData == nil)
        #expect(second.dHash == first.dHash)
    }

    @Test("Zoomed normalized ROI crop extracts sub-region and enforces <=1024px JPEG output")
    func processesZoomedNormalizedROI() throws {
        let source = makeTestImage(width: 2400, height: 1600) { (x: Int, y: Int) -> UInt8 in
            let xPart: Int = (x / 4) * 5
            let yPart: Int = (y / 4) * 3
            return UInt8((xPart + yPart) % 256)
        }
        // Crop central 50% x 50% region -> 1200x800 pixels -> scaled down to 1024x683
        let roi = NormalizedRect(x: 250, y: 250, width: 500, height: 500)
        let result = try ScreenCapturer.processZoomedROI(
            source,
            normalizedROI: roi,
            previousHash: nil,
            maxLongEdge: 1024,
            jpegQuality: 0.7
        )

        #expect(!result.unchanged)
        #expect(result.pixelWidth == 1024)
        #expect(result.pixelHeight == 683)
        #expect(result.jpegData != nil)
        #expect(result.roiRect == CGRect(x: 600, y: 400, width: 1200, height: 800))

        // Invalid zero-area ROI throws scalingFailed
        let emptyROI = NormalizedRect(x: 500, y: 500, width: 0, height: 0)
        #expect(throws: ScreenCaptureError.scalingFailed) {
            _ = try ScreenCapturer.processZoomedROI(source, normalizedROI: emptyROI)
        }
    }
}
