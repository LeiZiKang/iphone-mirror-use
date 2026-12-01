import CoreGraphics
import Foundation
import Vision

public enum VisionOCR {
    /// Runs Apple native Vision text recognition on an iPhone Mirroring capture and maps bounding boxes
    /// into window-local logical coordinates (top-left origin).
    public static func recognize(
        in image: CGImage,
        window: MirrorWindowInfo,
        cropOrigin: CGPoint = .zero,
        cropLogicalSize: CGSize? = nil,
        query: String? = nil,
        caseSensitive: Bool = false,
        fast: Bool = false
    ) throws -> OCRResult {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = fast ? .fast : .accurate
        request.usesLanguageCorrection = !fast
        // Keep recognition languages focused (zh-Hans + en-US) for optimal Apple Neural Engine speed.
        request.recognitionLanguages = fast ? ["en-US"] : ["zh-Hans", "en-US"]

        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try handler.perform([request])

        let observations = request.results ?? []
        let regionW = cropLogicalSize.map { Double($0.width) } ?? window.frame.width
        let regionH = cropLogicalSize.map { Double($0.height) } ?? window.frame.height

        var allItems: [OCRItem] = []
        allItems.reserveCapacity(observations.count)

        for obs in observations {
            guard let top = obs.topCandidates(1).first else { continue }
            let text = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }

            // Vision boundingBox uses bottom-left normalized coordinates [0, 1].
            let bb = obs.boundingBox
            let x = cropOrigin.x + Double(bb.origin.x) * Double(regionW)
            let y = cropOrigin.y + (1.0 - Double(bb.origin.y + bb.size.height)) * Double(regionH)
            let w = Double(bb.size.width) * Double(regionW)
            let h = Double(bb.size.height) * Double(regionH)

            // Drop low-confidence macOS titlebar/status-bar icon artifacts (signal bars, battery glyph, window icons).
            if y < 82.0 && top.confidence < 0.45 {
                continue
            }

            let box = RectDTO(
                x: (x * 10).rounded() / 10,
                y: (y * 10).rounded() / 10,
                width: (w * 10).rounded() / 10,
                height: (h * 10).rounded() / 10
            )
            let center = PointDTO(
                x: ((x + w / 2.0) * 10).rounded() / 10,
                y: ((y + h / 2.0) * 10).rounded() / 10
            )
            allItems.append(OCRItem(
                text: text,
                confidence: Double(top.confidence),
                box: box,
                center: center
            ))
        }

        // Sort reading order: top-to-bottom, then left-to-right.
        allItems.sort { lhs, rhs in
            if abs(lhs.box.y - rhs.box.y) > 8.0 {
                return lhs.box.y < rhs.box.y
            }
            return lhs.box.x < rhs.box.x
        }

        let (state, hint) = classifyScreenState(items: allItems)

        let filtered: [OCRItem]
        if let q = query, !q.isEmpty {
            filtered = allItems.filter { item in
                if caseSensitive {
                    return item.text.contains(q)
                }
                return item.text.localizedCaseInsensitiveContains(q)
            }
        } else {
            filtered = allItems
        }

        return OCRResult(
            windowWidth: window.frame.width,
            windowHeight: window.frame.height,
            screenState: state,
            stateHint: hint,
            items: filtered
        )
    }

    public static func classifyScreenState(items: [OCRItem]) -> (MirrorScreenState, String?) {
        let joined = items.map(\.text).joined(separator: " | ")
        let lower = joined.lowercased()

        if lower.contains("iphone in use") || joined.contains("正在使用 iPhone") || joined.contains("iPhone正在使用") {
            return (.inUse, "iPhone is currently unlocked/in use physically. Lock the phone to resume mirroring.")
        }
        if lower.contains("connection paused") || joined.contains("连接已暂停") || lower.contains("unable to connect") || joined.contains("无法连接") {
            return (.paused, "iPhone Mirroring connection is paused or disconnected.")
        }
        if lower.contains("connecting to") || joined.contains("正在连接") {
            return (.connecting, "iPhone Mirroring is connecting to the device.")
        }
        if lower.contains("unlock your iphone") || lower.contains("enter your mac password")
            || lower.contains("touch id") || joined.contains("解锁 iPhone") || joined.contains("使用触控 ID") {
            return (.locked, "iPhone Mirroring requires unlocking on Mac or iPhone.")
        }
        return (.ready, nil)
    }
}
