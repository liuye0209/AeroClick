import CoreGraphics
import Foundation

/// Fast 64-bit perceptual difference hash (dHash) using a 9x8 grayscale downsample.
/// Used to detect visually unchanged screens and skip redundant vision LLM image uploads.
public enum ImageHasher: Sendable {
    public static let defaultUnchangedThreshold = 4

    /// Computes a 64-bit horizontal difference hash from a `CGImage`.
    /// Returns `nil` for zero-sized images or allocation failures.
    public static func dHash(of image: CGImage) -> UInt64? {
        guard image.width > 0, image.height > 0 else { return nil }

        return autoreleasepool {
            let width = 9
            let height = 8
            var pixels = [UInt8](repeating: 0, count: width * height)

            let colorSpace = CGColorSpaceCreateDeviceGray()
            guard let context = CGContext(
                data: &pixels,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else {
                return nil
            }

            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

            var hash: UInt64 = 0
            var bitIndex: UInt64 = 0
            for row in 0..<height {
                let rowOffset = row * width
                for col in 0..<(width - 1) {
                    if pixels[rowOffset + col] > pixels[rowOffset + col + 1] {
                        hash |= (1 << bitIndex)
                    }
                    bitIndex += 1
                }
            }
            return hash
        }
    }

    /// Returns the number of differing bits between two 64-bit perceptual hashes.
    public static func hammingDistance(_ lhs: UInt64, _ rhs: UInt64) -> Int {
        (lhs ^ rhs).nonzeroBitCount
    }

    /// Returns `true` when two hashes are within `threshold` bits (default `<= 4`), indicating an unchanged frame.
    public static func isUnchanged(
        _ lhs: UInt64,
        _ rhs: UInt64,
        threshold: Int = defaultUnchangedThreshold
    ) -> Bool {
        hammingDistance(lhs, rhs) <= max(0, threshold)
    }
}
