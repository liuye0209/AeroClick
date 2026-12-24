import CoreGraphics
import Foundation
import ImageIO
import os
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

    private struct RGBAPixel: Sendable {
        let r: UInt8
        let g: UInt8
        let b: UInt8
        let a: UInt8
    }

    private struct RedactionSamplePair: Sendable {
        let inside: RGBAPixel
        let outside: RGBAPixel
    }

    private func makeSolidRGBAImage(
        width: Int,
        height: Int,
        r: UInt8,
        g: UInt8,
        b: UInt8,
        a: UInt8
    ) throws -> CGImage {
        let pixelCount: Int = width * height
        var bytes = [UInt8](repeating: 0, count: pixelCount * 4)
        for index in 0..<pixelCount {
            let offset: Int = index * 4
            bytes[offset] = r
            bytes[offset + 1] = g
            bytes[offset + 2] = b
            bytes[offset + 3] = a
        }
        let colorSpace: CGColorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo: UInt32 = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let context = CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ), let image = context.makeImage() else {
            throw ScreenCaptureError.scalingFailed
        }
        return image
    }

    private func sampleRGBAPixel(
        _ image: CGImage,
        x: Int,
        yFromTop: Int
    ) throws -> RGBAPixel {
        let width: Int = image.width
        let height: Int = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace: CGColorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo: UInt32 = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let context = CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            throw ScreenCaptureError.scalingFailed
        }
        let drawRect = CGRect(x: 0, y: 0, width: width, height: height)
        context.draw(image, in: drawRect)
        let offset: Int = (yFromTop * width + x) * 4
        return RGBAPixel(
            r: bytes[offset],
            g: bytes[offset + 1],
            b: bytes[offset + 2],
            a: bytes[offset + 3]
        )
    }

    private func decodeJPEGImage(_ data: Data) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else {
            throw ScreenCaptureError.jpegEncodingFailed
        }
        return image
    }

    @Test("Fail-closed: captureDisplayRegion blocks capture and JPEG encoding when secure-field lookup is unavailable")
    func captureDisplayRegionFailsClosedWhenSecureLookupUnavailable() async throws {
        let reason = "ax_lookup_timed_out_or_failed"
        let captureRect = CGRect(x: 0, y: 0, width: 200, height: 100)
        let captureInvoked = OSAllocatedUnfairLock<Bool>(initialState: false)
        let fallbackImage: CGImage = try makeSolidRGBAImage(width: 200, height: 100, r: 240, g: 240, b: 240, a: 255)

        let lookup: @Sendable () async -> SecureFieldLookupResult = {
            .unavailable(reason)
        }
        let captureImage: @Sendable () async throws -> CGImage = {
            captureInvoked.withLock { $0 = true }
            return fallbackImage
        }

        await #expect(throws: ScreenCaptureError.secureFieldRedactionUnavailable(reason)) {
            _ = try await ScreenCapturer.captureDisplayRegion(
                capturedAXRect: captureRect,
                localROI: captureRect,
                previousHash: nil,
                secureFieldLookup: lookup,
                captureImage: captureImage
            )
        }

        let didInvokeCapture: Bool = captureInvoked.withLock { $0 }
        #expect(!didInvokeCapture)
        #expect(ScreenCaptureError.secureFieldRedactionUnavailable(reason).errorCode == .perceptionFailed)
    }

    @Test("Fail-closed: withActiveWindowFrame and SensitiveRegionRedactor block when secure-field lookup is unavailable")
    func withActiveWindowFrameFailsClosedWhenSecureLookupUnavailable() async throws {
        let reason = "accessibility_untrusted"
        let windowRect = CGRect(x: 0, y: 0, width: 200, height: 100)
        let captureInvoked = OSAllocatedUnfairLock<Bool>(initialState: false)
        let bodyInvoked = OSAllocatedUnfairLock<Bool>(initialState: false)
        let fallbackImage: CGImage = try makeSolidRGBAImage(width: 200, height: 100, r: 240, g: 240, b: 240, a: 255)

        let lookup: @Sendable () async -> SecureFieldLookupResult = {
            .unavailable(reason)
        }
        let captureImage: @Sendable () async throws -> CGImage = {
            captureInvoked.withLock { $0 = true }
            return fallbackImage
        }
        let body: @Sendable (CGImage, CGRect) throws -> Int = { _, _ in
            bodyInvoked.withLock { $0 = true }
            return 1
        }

        await #expect(throws: ScreenCaptureError.secureFieldRedactionUnavailable(reason)) {
            _ = try await ScreenCapturer.withActiveWindowFrame(
                windowAXFrame: windowRect,
                secureFieldLookup: lookup,
                captureImage: captureImage,
                body: body
            )
        }

        let didInvokeCapture: Bool = captureInvoked.withLock { $0 }
        let didInvokeBody: Bool = bodyInvoked.withLock { $0 }
        #expect(!didInvokeCapture)
        #expect(!didInvokeBody)

        #expect(throws: ScreenCaptureError.secureFieldRedactionUnavailable(reason)) {
            _ = try SensitiveRegionRedactor.redact(
                fallbackImage,
                capturedAXRect: windowRect,
                lookupResult: .unavailable(reason)
            )
        }
    }

    @Test("Verified empty secure-field lookup preserves normal captureDisplayRegion and withActiveWindowFrame output")
    func verifiedEmptySecureLookupAllowsNormalCapture() async throws {
        let captureRect = CGRect(x: 0, y: 0, width: 200, height: 100)
        let brightImage: CGImage = try makeSolidRGBAImage(width: 200, height: 100, r: 240, g: 240, b: 240, a: 255)

        let lookup: @Sendable () async -> SecureFieldLookupResult = {
            .verified([])
        }
        let captureImage: @Sendable () async throws -> CGImage = {
            brightImage
        }

        let captureResult = try await ScreenCapturer.captureDisplayRegion(
            capturedAXRect: captureRect,
            localROI: captureRect,
            previousHash: nil,
            secureFieldLookup: lookup,
            captureImage: captureImage
        )

        #expect(!captureResult.unchanged)
        #expect(captureResult.jpegData != nil)
        if let jpegData = captureResult.jpegData {
            #expect(jpegData.count > 100)
            #expect(jpegData[0] == 0xFF && jpegData[1] == 0xD8)
            let decoded: CGImage = try decodeJPEGImage(jpegData)
            let pixel: RGBAPixel = try sampleRGBAPixel(decoded, x: 130, yFromTop: 30)
            #expect(pixel.r >= 220 && pixel.g >= 220 && pixel.b >= 220)
        }

        let body: @Sendable (CGImage, CGRect) throws -> RGBAPixel = { image, frame in
            #expect(frame == captureRect)
            return try self.sampleRGBAPixel(image, x: 130, yFromTop: 30)
        }
        let framePixel: RGBAPixel = try await ScreenCapturer.withActiveWindowFrame(
            windowAXFrame: captureRect,
            secureFieldLookup: lookup,
            captureImage: captureImage,
            body: body
        )
        #expect(framePixel.r >= 230 && framePixel.g >= 230 && framePixel.b >= 230)
    }

    @Test("Verified non-empty secure-field lookup masks sensitive region black in captureDisplayRegion and withActiveWindowFrame")
    func verifiedSecureLookupMasksSensitiveRegion() async throws {
        let captureRect = CGRect(x: 0, y: 0, width: 200, height: 100)
        let secureRect = CGRect(x: 100, y: 20, width: 60, height: 20)
        let brightImage: CGImage = try makeSolidRGBAImage(width: 200, height: 100, r: 240, g: 240, b: 240, a: 255)

        let lookup: @Sendable () async -> SecureFieldLookupResult = {
            .verified([secureRect])
        }
        let captureImage: @Sendable () async throws -> CGImage = {
            brightImage
        }

        let frameSamples: RedactionSamplePair = try await ScreenCapturer.withActiveWindowFrame(
            windowAXFrame: captureRect,
            secureFieldLookup: lookup,
            captureImage: captureImage
        ) { @Sendable (image: CGImage, _: CGRect) throws -> RedactionSamplePair in
            let inside: RGBAPixel = try self.sampleRGBAPixel(image, x: 130, yFromTop: 30)
            let outside: RGBAPixel = try self.sampleRGBAPixel(image, x: 20, yFromTop: 20)
            return RedactionSamplePair(inside: inside, outside: outside)
        }
        #expect(frameSamples.inside.r == 0 && frameSamples.inside.g == 0 && frameSamples.inside.b == 0 && frameSamples.inside.a == 255)
        #expect(frameSamples.outside.r >= 230 && frameSamples.outside.g >= 230 && frameSamples.outside.b >= 230)

        let captureResult = try await ScreenCapturer.captureDisplayRegion(
            capturedAXRect: captureRect,
            localROI: captureRect,
            previousHash: nil,
            secureFieldLookup: lookup,
            captureImage: captureImage
        )
        #expect(captureResult.jpegData != nil)
        if let jpegData = captureResult.jpegData {
            let decoded: CGImage = try decodeJPEGImage(jpegData)
            let insideJPEG: RGBAPixel = try sampleRGBAPixel(decoded, x: 130, yFromTop: 30)
            let outsideJPEG: RGBAPixel = try sampleRGBAPixel(decoded, x: 20, yFromTop: 20)
            #expect(insideJPEG.r <= 15 && insideJPEG.g <= 15 && insideJPEG.b <= 15)
            #expect(outsideJPEG.r >= 220 && outsideJPEG.g >= 220 && outsideJPEG.b >= 220)
        }
    }
}
