import CoreGraphics
import Foundation

/// Ultra-fast 32x64 grayscale frame fingerprinting for detecting UI transitions and stability
/// without fixed multi-second sleeps.
public enum FrameDiff {
    public struct Fingerprint: Equatable, Sendable {
        public let pixels: [UInt8]
        public let width: Int
        public let height: Int

        /// Normalized mean absolute pixel difference in [0.0, 1.0].
        public func difference(from other: Fingerprint) -> Double {
            guard pixels.count == other.pixels.count, !pixels.isEmpty else { return 1.0 }
            var sum: Int = 0
            for i in 0..<pixels.count {
                sum += abs(Int(pixels[i]) - Int(other.pixels[i]))
            }
            return Double(sum) / (Double(pixels.count) * 255.0)
        }
    }

    public static func compute(from image: CGImage, width: Int = 32, height: Int = 64) -> Fingerprint? {
        let colorSpace = CGColorSpaceCreateDeviceGray()
        var buffer = [UInt8](repeating: 0, count: width * height)
        let ok = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: width,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else {
                return false
            }
            ctx.interpolationQuality = .low
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard ok else { return nil }
        return Fingerprint(pixels: buffer, width: width, height: height)
    }
}
