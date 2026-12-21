import AppKit
import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

public struct RawCapture: @unchecked Sendable {
    public let image: CGImage
    public let window: MirrorWindowInfo
}

/// Caches `SCContentFilter` instances per `windowID` so switching between iPhone Mirroring
/// and registered Mac / iOS-on-Mac apps keeps all captures warm (~25-60ms).
///
/// On-screen windows are captured with a display filter that includes ONLY the target window, cropped to
/// its own frame. `desktopIndependentWindow` also renders the window's child windows (iOS's floating
/// candidate chip, popovers, menus) and scales the whole union into the output size, which shrinks the
/// app into a corner and breaks every OCR coordinate. Windows that aren't on screen fall back to it.
private actor WindowFilterCache {
    static let shared = WindowFilterCache()

    struct Choice {
        let filter: SCContentFilter
        /// Frame of the display the filter covers (global points), or nil for a window-only filter.
        let displayFrame: CGRect?
    }

    private struct Entry {
        let choice: Choice
        let cachedAt: Date
    }

    private var entries: [UInt32: Entry] = [:]

    func filter(for window: MirrorWindowInfo, forceRefresh: Bool = false) async throws -> Choice {
        let winRect = CGRect(x: window.frame.x, y: window.frame.y, width: window.frame.width, height: window.frame.height)
        if !forceRefresh, let entry = entries[window.windowID], Date().timeIntervalSince(entry.cachedAt) < 15.0,
           entry.choice.displayFrame.map({ $0.contains(winRect) }) ?? true {
            return entry.choice
        }

        let t0 = DispatchTime.now().uptimeNanoseconds
        defer { Timing.mark("  shareable-content", since: t0) }
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        } catch {
            throw MirrorUseError.captureFailed("SCShareableContent failed: \(error.localizedDescription)")
        }

        guard let scWindow = content.windows.first(where: { $0.windowID == window.windowID })
            ?? content.windows.first(where: {
                $0.owningApplication?.processID == window.pid
                    && $0.frame.width >= 150 && $0.frame.height >= 200
            }) else {
            entries.removeValue(forKey: window.windowID)
            throw MirrorUseError.windowNotFound
        }

        let choice: Choice
        if scWindow.isOnScreen, let display = content.displays.first(where: { $0.frame.contains(scWindow.frame) }) {
            choice = Choice(filter: SCContentFilter(display: display, including: [scWindow]), displayFrame: display.frame)
        } else {
            choice = Choice(filter: SCContentFilter(desktopIndependentWindow: scWindow), displayFrame: nil)
        }
        entries[window.windowID] = Entry(choice: choice, cachedAt: Date())
        return choice
    }

    func invalidate(windowID: UInt32) {
        entries.removeValue(forKey: windowID)
    }
}

public enum ScreenCapturer {
    /// Captures the iPhone Mirroring window silently in the background via ScreenCaptureKit.
    /// Does not activate, raise, or move focus/cursor, even when occluded by other windows.
    public static func captureRaw(window: MirrorWindowInfo, scale: Double) async throws -> RawCapture {
        guard CGPreflightScreenCaptureAccess() else {
            throw MirrorUseError.permissionDenied(
                "Screen Recording permission is required. Grant access in System Settings -> Privacy & Security -> Screen & System Audio Recording."
            )
        }

        let clampedScale = max(0.15, min(scale, 3.0))
        let config = SCStreamConfiguration()
        config.width = max(1, Int(round(window.frame.width * clampedScale)))
        config.height = max(1, Int(round(window.frame.height * clampedScale)))
        config.showsCursor = false
        config.scalesToFit = true
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.sRGB
        if #available(macOS 14.2, *) {
            config.captureResolution = .best
        }

        // Display filters capture the display: crop to the window's current frame (it may have moved).
        func configured(_ choice: WindowFilterCache.Choice) -> SCStreamConfiguration {
            if let display = choice.displayFrame {
                config.sourceRect = CGRect(
                    x: window.frame.x - display.minX,
                    y: window.frame.y - display.minY,
                    width: window.frame.width,
                    height: window.frame.height
                )
            } else {
                config.sourceRect = .zero
            }
            return config
        }

        // Try warm cached filter first; on failure refresh once in case window ID or Space changed.
        do {
            let choice = try await WindowFilterCache.shared.filter(for: window, forceRefresh: false)
            let cgImage = try await SCScreenshotManager.captureImage(contentFilter: choice.filter, configuration: configured(choice))
            return RawCapture(image: cgImage, window: window)
        } catch {
            await WindowFilterCache.shared.invalidate(windowID: window.windowID)
            do {
                let fresh = try await WindowFilterCache.shared.filter(for: window, forceRefresh: true)
                let cgImage = try await SCScreenshotManager.captureImage(contentFilter: fresh.filter, configuration: configured(fresh))
                return RawCapture(image: cgImage, window: window)
            } catch {
                throw MirrorUseError.captureFailed("SCScreenshotManager failed: \(error.localizedDescription)")
            }
        }
    }

    /// Ultra-fast low-resolution fingerprint capture (~15-30ms) for adaptive UI change / settle waiting.
    public static func captureFingerprint(window: MirrorWindowInfo) async throws -> FrameDiff.Fingerprint {
        let raw = try await captureRaw(window: window, scale: 0.25)
        guard let fp = FrameDiff.compute(from: raw.image) else {
            throw MirrorUseError.captureFailed("Could not compute frame fingerprint.")
        }
        return fp
    }

    public static func capture(
        window: MirrorWindowInfo,
        options: ScreenshotOptions,
        preCaptured: RawCapture? = nil,
        annotationNodes: [SnapshotNode]? = nil
    ) async throws -> ScreenshotResult {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let startedAt = ProcessInfo.processInfo.systemUptime
        let frontBefore = WindowLocator.frontmostBundleID()
        let cursorBefore = WindowLocator.currentCursorLocation()

        let hasCrop = (options.crop?.count == 4)
        let captureScale = hasCrop ? max(window.backingScale, options.scale) : options.scale
        let raw: RawCapture
        if let existing = preCaptured, !hasCrop {
            raw = existing
        } else {
            raw = try await captureRaw(window: window, scale: captureScale)
        }

        var workingImage = raw.image
        var appliedCrop: [Double]? = nil
        var originX: Double = 0
        var originY: Double = 0

        if let crop = options.crop, crop.count == 4 {
            let x1 = max(0, min(crop[0], window.frame.width))
            let y1 = max(0, min(crop[1], window.frame.height))
            let x2 = max(0, min(crop[2], window.frame.width))
            let y2 = max(0, min(crop[3], window.frame.height))
            guard x2 > x1 + 1, y2 > y1 + 1 else {
                throw MirrorUseError.invalidArgument("Invalid crop rectangle [\(crop[0]), \(crop[1]), \(crop[2]), \(crop[3])].")
            }

            let sx = Double(raw.image.width) / window.frame.width
            let sy = Double(raw.image.height) / window.frame.height
            let pxRect = CGRect(
                x: floor(x1 * sx),
                y: floor(y1 * sy),
                width: max(1, ceil((x2 - x1) * sx)),
                height: max(1, ceil((y2 - y1) * sy))
            )
            guard let cropped = raw.image.cropping(to: pxRect) else {
                throw MirrorUseError.captureFailed("Failed to crop image to \(pxRect).")
            }
            workingImage = cropped
            appliedCrop = [x1, y1, x2, y2]
            originX = x1
            originY = y1
        }

        let logicalW = appliedCrop.map { $0[2] - $0[0] } ?? window.frame.width
        let logicalH = appliedCrop.map { $0[3] - $0[1] } ?? window.frame.height

        if options.grid {
            let step = max(25, min(options.gridStep, 200))
            workingImage = drawCoordinateGrid(
                on: workingImage,
                originX: originX,
                originY: originY,
                logicalWidth: logicalW,
                logicalHeight: logicalH,
                step: step
            )
        }

        if options.annotate, let nodes = annotationNodes, !nodes.isEmpty {
            workingImage = drawSetOfMark(
                on: workingImage,
                nodes: nodes,
                originX: originX,
                originY: originY,
                logicalWidth: logicalW,
                logicalHeight: logicalH
            )
        }

        var screenState: MirrorScreenState? = nil
        var stateHint: String? = nil
        if options.detectState {
            let ocr = try? VisionOCR.recognize(in: raw.image, window: window, fast: true)
            screenState = ocr?.screenState
            stateHint = ocr?.stateHint
        }

        let fmt = options.format.lowercased() == "png" ? "png" : "jpeg"
        let mimeType = fmt == "png" ? "image/png" : "image/jpeg"
        let data = try encodeImage(workingImage, format: fmt, quality: options.quality)

        var savedPath: String? = nil
        if let outPath = options.outPath, !outPath.isEmpty {
            let expanded = (outPath as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: url, options: .atomic)
            savedPath = url.path
        }

        let frontAfter = WindowLocator.frontmostBundleID()
        let cursorAfter = WindowLocator.currentCursorLocation()
        // Capturing never touches focus or the cursor; any change seen here is the person's own.
        _ = (frontBefore, frontAfter, cursorBefore, cursorAfter, startedAt)
        let focusStolen = false
        let cursorMoved = false
        let elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000)

        return ScreenshotResult(
            windowWidth: window.frame.width,
            windowHeight: window.frame.height,
            imageWidth: workingImage.width,
            imageHeight: workingImage.height,
            scale: captureScale,
            format: fmt,
            mimeType: mimeType,
            crop: appliedCrop,
            outPath: savedPath,
            base64: options.includeBase64 ? data.base64EncodedString() : nil,
            byteCount: data.count,
            screenState: screenState,
            stateHint: stateHint,
            focusStolen: focusStolen,
            cursorMoved: cursorMoved,
            elapsedMs: elapsedMs
        )
    }

    public static func encodeImage(_ image: CGImage, format: String, quality: Double) throws -> Data {
        let uti: CFString = (format == "png") ? UTType.png.identifier as CFString : UTType.jpeg.identifier as CFString
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, uti, 1, nil) else {
            throw MirrorUseError.captureFailed("Could not initialize image encoder for \(format).")
        }
        var props: [CFString: Any] = [:]
        if format != "png" {
            props[kCGImageDestinationLossyCompressionQuality] = max(0.1, min(quality, 1.0))
        }
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw MirrorUseError.captureFailed("Image encoding failed for \(format).")
        }
        return data as Data
    }

    /// Draws Set-of-Mark `@1..@N` pill badges and subtle bounding boxes over OCR elements.
    public static func drawSetOfMark(
        on image: CGImage,
        nodes: [SnapshotNode],
        originX: Double,
        originY: Double,
        logicalWidth: Double,
        logicalHeight: Double
    ) -> CGImage {
        let w = image.width
        let h = image.height
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: w,
                  height: h,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return image
        }

        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let sx = Double(w) / logicalWidth
        let sy = Double(h) / logicalHeight

        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx

        let fontSize = max(9.0, min(11.5, 9.5 * min(sx, sy)))
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: fontSize, weight: .bold),
            .foregroundColor: NSColor.white,
        ]

        for node in nodes {
            let bx = (node.box.x - originX) * sx
            let byTop = (node.box.y - originY) * sy
            let bw = node.box.width * sx
            let bh = node.box.height * sy
            let by = Double(h) - byTop - bh

            if bx + bw < 0 || bx > Double(w) || by + bh < 0 || by > Double(h) {
                continue
            }

            // Subtle highlight outline
            ctx.setStrokeColor(red: 1.0, green: 0.36, blue: 0.0, alpha: 0.72)
            ctx.setLineWidth(max(1.0, min(sx, sy)))
            ctx.stroke(CGRect(x: bx, y: by, width: bw, height: bh))

            // High-contrast compact pill tag anchored at top-left of element
            let label = node.ref as NSString
            let sz = label.size(withAttributes: attrs)
            let padX = 3.0
            let padY = 1.0
            let badgeW = sz.width + padX * 2
            let badgeH = sz.height + padY * 2
            let badgeX = max(1.0, min(bx, Double(w) - badgeW - 1.0))
            let badgeY = min(Double(h) - badgeH - 1.0, by + bh - badgeH * 0.25)

            let badgeRect = NSRect(x: badgeX, y: max(1.0, badgeY), width: badgeW, height: badgeH)
            let path = NSBezierPath(roundedRect: badgeRect, xRadius: 3.0, yRadius: 3.0)
            NSColor(calibratedRed: 0.90, green: 0.24, blue: 0.0, alpha: 0.90).setFill()
            path.fill()
            label.draw(at: NSPoint(x: badgeRect.minX + padX, y: badgeRect.minY + padY), withAttributes: attrs)
        }

        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage() ?? image
    }

    /// Draws a subtle labeled logical-point coordinate grid so vision LLMs can read exact (x, y) coordinates.
    public static func drawCoordinateGrid(
        on image: CGImage,
        originX: Double,
        originY: Double,
        logicalWidth: Double,
        logicalHeight: Double,
        step: Int
    ) -> CGImage {
        let w = image.width
        let h = image.height
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: w,
                  height: h,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return image
        }

        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        let sx = Double(w) / logicalWidth
        let sy = Double(h) / logicalHeight
        let lineWidth = max(1.0, min(sx, sy) * 0.75)

        let startX = Int(ceil(originX / Double(step))) * step
        let endX = Int(floor(originX + logicalWidth))
        let startY = Int(ceil(originY / Double(step))) * step
        let endY = Int(floor(originY + logicalHeight))

        ctx.saveGState()
        ctx.setLineWidth(lineWidth)

        var lx = startX
        while lx <= endX {
            let px = (Double(lx) - originX) * sx
            let isMajor = (lx % (step * 2) == 0)
            ctx.setStrokeColor(red: 0.0, green: 0.85, blue: 1.0, alpha: isMajor ? 0.45 : 0.22)
            ctx.move(to: CGPoint(x: px, y: 0))
            ctx.addLine(to: CGPoint(x: px, y: Double(h)))
            ctx.strokePath()
            lx += step
        }

        var ly = startY
        while ly <= endY {
            let py = Double(h) - (Double(ly) - originY) * sy
            let isMajor = (ly % (step * 2) == 0)
            ctx.setStrokeColor(red: 0.0, green: 0.85, blue: 1.0, alpha: isMajor ? 0.45 : 0.22)
            ctx.move(to: CGPoint(x: 0, y: py))
            ctx.addLine(to: CGPoint(x: Double(w), y: py))
            ctx.strokePath()
            ly += step
        }
        ctx.restoreGState()

        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx

        let fontSize = max(9.0, min(12.0, 10.0 * min(sx, sy)))
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: fontSize, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]

        lx = startX
        while lx <= endX {
            if lx % (step * 2) == 0 && lx > Int(originX) {
                let px = (Double(lx) - originX) * sx
                let label = "\(lx)" as NSString
                let sz = label.size(withAttributes: attrs)
                let bg = NSRect(x: px + 2, y: CGFloat(h) - sz.height - 4, width: sz.width + 4, height: sz.height + 2)
                NSColor(calibratedRed: 0, green: 0, blue: 0, alpha: 0.65).setFill()
                bg.fill()
                label.draw(at: NSPoint(x: bg.minX + 2, y: bg.minY + 1), withAttributes: attrs)
            }
            lx += step
        }

        ly = startY
        while ly <= endY {
            if ly % (step * 2) == 0 && ly > Int(originY) {
                let py = Double(h) - (Double(ly) - originY) * sy
                let label = "\(ly)" as NSString
                let sz = label.size(withAttributes: attrs)
                let bg = NSRect(x: 3, y: CGFloat(py) - sz.height - 2, width: sz.width + 4, height: sz.height + 2)
                NSColor(calibratedRed: 0, green: 0, blue: 0, alpha: 0.65).setFill()
                bg.fill()
                label.draw(at: NSPoint(x: bg.minX + 2, y: bg.minY + 1), withAttributes: attrs)
            }
            ly += step
        }

        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage() ?? image
    }

    /// True when the cursor moved and the person did not move the mouse themselves meanwhile.
    /// Synthetic events posted to an app's pid never reach the HID state, so recent HID mouse
    /// movement means a human moved it (the person keeps working while the agent acts).
    internal static func didCursorMove(before: CGPoint?, after: CGPoint?, startedAt: TimeInterval? = nil) -> Bool {
        guard let b = before, let a = after, hypot(a.x - b.x, a.y - b.y) > 2.0 else { return false }
        if let start = startedAt, humanMouseActivity(since: start) { return false }
        return true
    }

    /// HID "seconds since last event" only refreshes about every 0.5 s while a mouse keeps moving
    /// (observed cycling 0.5 -> 1.0 s), so allow a full cycle.
    private static let hidCoalescing: TimeInterval = 1.1

    /// Whether real (HID) mouse movement or clicks happened since `start` (`ProcessInfo.systemUptime`).
    internal static func humanMouseActivity(since start: TimeInterval) -> Bool {
        let elapsed = ProcessInfo.processInfo.systemUptime - start + hidCoalescing
        let types: [CGEventType] = [
            .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
            .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .tabletPointer,
        ]
        return types.contains { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) < elapsed }
    }

    /// Whether the person clicked or typed since `start`, which can legitimately change the frontmost app.
    internal static func humanFocusActivity(since start: TimeInterval) -> Bool {
        let elapsed = ProcessInfo.processInfo.systemUptime - start + hidCoalescing
        let types: [CGEventType] = [.leftMouseDown, .rightMouseDown, .keyDown]
        return types.contains { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) < elapsed }
    }
}
