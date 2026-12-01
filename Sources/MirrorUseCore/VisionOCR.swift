import CoreGraphics
import CoreText
import Foundation
import Vision

public enum VisionOCR {
    /// Loads the accurate zh-Hans/en-US text model in the background. The first recognition in a fresh
    /// process can otherwise take 2-15 s; long-lived processes (MCP server, daemon) call this at launch
    /// so the agent's first snapshot is as fast as the rest.
    public static func prewarm() {
        DispatchQueue.global(qos: .userInitiated).async {
            // Real glyphs are needed: on a blank image Vision skips the recognizer and nothing loads.
            let size = CGSize(width: 640, height: 120)
            guard let ctx = CGContext(
                data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return }
            ctx.setFillColor(CGColor(gray: 1, alpha: 1))
            ctx.fill(CGRect(origin: .zero, size: size))
            let font = CTFontCreateWithName("PingFang SC" as CFString, 34, nil)
            let attrs: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1),
            ]
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: "立即沟通 Search 职位 iOS", attributes: attrs))
            ctx.textPosition = CGPoint(x: 20, y: 44)
            CTLineDraw(line, ctx)
            guard let image = ctx.makeImage() else { return }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            request.recognitionLanguages = ["zh-Hans", "en-US"]
            try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        }
    }

    /// Runs Apple native Vision text recognition on an iPhone Mirroring capture and maps bounding boxes
    /// into window-local logical coordinates (top-left origin).
    /// Average brightness under ~35%, from a 32x32 thumbnail.
    static func isMostlyDark(_ image: CGImage) -> Bool {
        var px = [UInt8](repeating: 0, count: 32 * 32)
        let ok = px.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 32,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: 32, height: 32))
            return true
        }
        guard ok else { return false }
        return Double(px.reduce(0) { $0 + Int($1) }) / Double(px.count) < 0.35 * 255
    }

    static func inverted(_ image: CGImage) -> CGImage? {
        let w = image.width, h = image.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: w, height: h)
        ctx.draw(image, in: rect)
        ctx.setBlendMode(.difference)
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(rect)
        return ctx.makeImage()
    }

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

        let regionW = cropLogicalSize.map { Double($0.width) } ?? window.frame.width
        let regionH = cropLogicalSize.map { Double($0.height) } ?? window.frame.height
        // Vision misses light text on a dark screen (51job's dark search page read as nothing but the
        // clock); the same frame inverted to dark-on-light reads fully. One pass either way.
        let ocrImage = isMostlyDark(image) ? (inverted(image) ?? image) : image

        let handler = VNImageRequestHandler(cgImage: ocrImage, options: [:])
        try handler.perform([request])

        let observations = request.results ?? []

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

        allItems = ClippedLineFilter.removeClipped(allItems, image: image, regionHeight: Double(regionH), cropOriginY: Double(cropOrigin.y))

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


/// Drops text lines that a list's edge cuts in half. When a list scrolls under a sticky header or a tab
/// bar, Vision reads the visible half of a line as garbage ("買父工：猫头脚"). Such a fragment is both
/// shorter than the page's normal lines and sits on a straight edge that runs across the whole window
/// (the container's border) or on the image's own edge. Real small text (a "U3D" tag, a caption) never
/// sits on such an edge, so it stays. Measured on BOSS直聘: fragments scored 0.70, real text at most 0.38.
enum ClippedLineFilter {
    static func removeClipped(_ items: [OCRItem], image: CGImage, regionHeight: Double, cropOriginY: Double) -> [OCRItem] {
        guard items.count >= 5, regionHeight > 0, let gray = GrayImage(image) else { return items }
        let heights = items.map(\.box.height).sorted()
        let median = heights[heights.count / 2]
        let scale = Double(gray.height) / regionHeight
        let debug = ProcessInfo.processInfo.environment["MIRROR_USE_CLIP_DEBUG"] != nil
        return items.filter { item in
            guard item.box.height < 0.8 * median else { return true }
            // Squashed far below a whole line, or Japanese kana from a Chinese/English reading: a line
            // half-covered by a same-colored bar (no edge to find) or tiny map labels. Never real text.
            if let ratio = squashRatio(item), ratio < 0.7 {
                if debug { fputs("[clip] dropped squashed \"\(item.text)\" ratio=\(ratio)\n", stderr) }
                return false
            }
            if containsKana(item.text) {
                if debug { fputs("[clip] dropped kana \"\(item.text)\"\n", stderr) }
                return false
            }
            guard looksCutInHalf(item) else { return true }
            let top = Int(((item.box.y - cropOriginY) * scale).rounded())
            let bottom = Int(((item.box.y - cropOriginY + item.box.height) * scale).rounded())
            let span = max(2, Int(item.box.height * scale * 0.35))
            let onEdge = (top - 2 ..< top + span).contains { gray.edgeFraction(at: $0) >= 0.55 }
                || (bottom - span ..< bottom + 3).contains { gray.edgeFraction(at: $0) >= 0.55 }
            if onEdge, debug {
                fputs("[clip] dropped \"\(item.text)\" y=\(item.box.y) h=\(item.box.height) (median \(median))\n", stderr)
            }
            return !onEdge
        }
    }

    /// Chinese characters are roughly square, so a line whose height is well under its width per
    /// character lost part of its height. Small but whole text (a badge's "AI简历", ratio ~1.0) passes;
    /// half-hidden rows measured 0.75-0.78. Only applied to mostly-CJK text, where widths are predictable.
    static func looksCutInHalf(_ item: OCRItem) -> Bool {
        squashRatio(item).map { $0 < 0.85 } ?? false
    }

    /// Hiragana or katakana (not the "・" and "ー" Chinese text also uses).
    static func containsKana(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x3041...0x309F).contains($0.value) || (0x30A1...0x30FA).contains($0.value) }
    }

    /// Height over width-per-character for mostly-CJK text (about 1.0 for a whole line), else nil.
    static func squashRatio(_ item: OCRItem) -> Double? {
        var ems = 0.0
        var wide = 0
        var count = 0
        for scalar in item.text.unicodeScalars {
            count += 1
            if isWide(scalar) {
                ems += 1
                wide += 1
            } else {
                ems += scalar == " " ? 0.3 : 0.55
            }
        }
        guard count > 0, Double(wide) / Double(count) >= 0.5, ems > 0 else { return nil }
        let emWidth = item.box.width / ems
        return emWidth > 0 ? item.box.height / emWidth : nil
    }

    private static func isWide(_ s: Unicode.Scalar) -> Bool {
        switch s.value {
        case 0x1100...0x115F, 0x2E80...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE30...0xFE4F,
             0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x20000...0x3FFFD:
            return true
        default:
            return false
        }
    }

    /// 8-bit grayscale copy of the capture, for cheap row comparisons.
    struct GrayImage {
        let width: Int
        let height: Int
        let pixels: [UInt8]

        init?(_ image: CGImage) {
            let width = image.width
            let height = image.height
            guard width > 8, height > 8 else { return nil }
            var buffer = [UInt8](repeating: 0, count: width * height)
            let ok = buffer.withUnsafeMutableBytes { raw -> Bool in
                guard let ctx = CGContext(
                    data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                ) else { return false }
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }
            guard ok else { return nil }
            self.width = width
            self.height = height
            self.pixels = buffer
        }

        /// Share of columns whose brightness changes across row `y` (comparing y-2 with y+2). A
        /// container border scores high across the whole width; a line of text does not. The image's
        /// own top and bottom count as edges.
        func edgeFraction(at y: Int) -> Double {
            guard y >= 2, y < height - 2 else { return 1 }
            // A bitmap context stores the image's top row first.
            let above = (y - 2) * width
            let below = (y + 2) * width
            var changed = 0
            var total = 0
            var x = 0
            while x < width {
                if abs(Int(pixels[above + x]) - Int(pixels[below + x])) >= 6 { changed += 1 }
                total += 1
                x += 3
            }
            return Double(changed) / Double(max(1, total))
        }
    }
}
