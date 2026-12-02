import AppKit
import ScreenCaptureKit

struct MenuBarImage {
    let image: NSImage
    let dark: Bool
    let width: CGFloat
}

/// Captures only the menu-bar strip, never stores screenshots, and extracts the original glyph.
@MainActor
final class MenuBarImages {
    private(set) static var backgroundDark: [CGDirectDisplayID: Bool] = [:]
    static var authorized: Bool { CGPreflightScreenCaptureAccess() }

    static func requestAccess() {
        CGRequestScreenCaptureAccess()
        if !authorized, let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    static func sameGeometry(_ first: [MenuItem], _ second: [MenuItem]) -> Bool {
        guard first.count == second.count else { return false }
        let other = Dictionary(second.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return first.allSatisfy { item in
            guard let next = other[item.id] else { return false }
            return item.pid == next.pid && item.frame == next.frame && item.label == next.label
        }
    }

    /// AX can report stale frames while an item is hidden or animating.
    /// Require the item to be live-visible in MenuBarAgent, settle across a quiet interval,
    /// and remain identical immediately after the screenshot capture.
    static func captureStable(_ items: [MenuItem], refresh: (String) async -> [MenuItem]) async throws -> [String: MenuBarImage] {
        guard !items.isEmpty else { return [:] }
        let ids = Set(items.map(\.id)), bundles = Set(items.map(\.bundle)).sorted()
        func snapshot() async -> [MenuItem] {
            var result: [MenuItem] = []
            for bundle in bundles {
                result += await refresh(bundle).filter {
                    ids.contains($0.id) && $0.isVisibleOnBar && $0.frame.width > 1 && $0.frame.height > 1
                }
            }
            return result
        }
        var before = await snapshot()
        var best: [String: MenuBarImage] = [:]
        for _ in 0..<6 {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(250))
            let settled = await snapshot()
            let previous = Dictionary(before.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            let candidates = settled.filter { item in
                guard best[item.id] == nil, let old = previous[item.id] else { return false }
                return sameGeometry([old], [item])
            }
            if !candidates.isEmpty {
                let captured = try await capture(candidates)
                let after = await snapshot()
                let next = Dictionary(after.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                for item in candidates {
                    guard let updated = next[item.id], sameGeometry([item], [updated]),
                          let glyph = captured[item.id] else { continue }
                    best[item.id] = glyph
                }
                before = after
                if ids.allSatisfy({ best[$0] != nil }) { return best }
            } else { before = settled }
        }
        return best
    }

    static func cropRect(_ frame: CGRect, scale: CGFloat) -> CGRect {
        // Outward rounding can include a bright pixel from a neighboring icon.
        let left = ceil(frame.minX * scale), top = ceil(frame.minY * scale)
        return CGRect(x: left, y: top, width: max(0, floor(frame.maxX * scale) - left),
                      height: max(0, floor(frame.maxY * scale) - top))
    }

    static func capture(_ items: [MenuItem]) async throws -> [String: MenuBarImage] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        var result: [String: MenuBarImage] = [:]
        for screen in NSScreen.screens {
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                  let display = content.displays.first(where: { $0.displayID == number.uint32Value }) else { continue }
            let bounds = CGDisplayBounds(display.displayID)
            let height = max(NSStatusBar.system.thickness, screen.safeAreaInsets.top, 24)
            let strip = CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: height)
            let visible = items.filter { $0.isVisibleOnBar && strip.contains($0.frame) && $0.frame.width > 1 && $0.frame.height > 1 }
            guard !visible.isEmpty || items.isEmpty else { continue }
            let own = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
            let filter = SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [])
            filter.includeMenuBar = true
            let scale = CGFloat(filter.pointPixelScale)
            let config = SCStreamConfiguration()
            config.sourceRect = CGRect(x: 0, y: 0, width: bounds.width, height: height)
            config.width = Int(bounds.width * scale); config.height = Int(height * scale)
            config.showsCursor = false; config.captureResolution = .best
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            backgroundDark[display.displayID] = isDark(image)
            var foregroundVotes: [Bool] = []
            for item in visible {
                let rect = cropRect(item.frame.offsetBy(dx: -bounds.minX, dy: -bounds.minY), scale: scale)
                guard let crop = image.cropping(to: rect), let glyph = extract(crop, points: item.frame.size) else { continue }
                result[item.id] = glyph
                if glyph.image.isTemplate { foregroundVotes.append(glyph.dark) }
            }
            if !foregroundVotes.isEmpty {
                backgroundDark[display.displayID] = foregroundVotes.filter { $0 }.count * 2 >= foregroundVotes.count
            }
        }
        return result
    }

    private static func isDark(_ image: CGImage) -> Bool {
        var bytes = [UInt8](repeating: 0, count: 128 * 4)
        return bytes.withUnsafeMutableBytes { pixels in
            guard let context = CGContext(data: pixels.baseAddress, width: 128, height: 1, bitsPerComponent: 8,
                bytesPerRow: 128 * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: 128, height: 1))
            let luminance = stride(from: 0, to: pixels.count, by: 4).reduce(0.0) {
                $0 + 0.2126 * Double(pixels[$1]) + 0.7152 * Double(pixels[$1 + 1]) + 0.0722 * Double(pixels[$1 + 2])
            }
            return luminance / 128 < 128
        }
    }

    private nonisolated static func median3(_ a: Double, _ b: Double, _ c: Double) -> Double {
        max(min(a, b), min(max(a, b), c))
    }

    /// Estimate the wallpaper behind each pixel from local 3-pixel median margins at top/bottom.
    /// Preserve original color for colored glyphs and small high-saturation unread dots;
    /// monochrome glyphs become adaptive templates.
    static func extract(_ image: CGImage, points: CGSize) -> MenuBarImage? {
        let w = image.width, h = image.height
        guard w > 2, h > 4, w < 2048, h < 256 else { return nil }
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        return pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8,
                bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return nil }
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            func sampleMargin(x: Int, y: Int) -> [Double] {
                let x0 = max(0, x - 1), x1 = x, x2 = min(w - 1, x + 1)
                let i0 = (y * w + x0) * 4, i1 = (y * w + x1) * 4, i2 = (y * w + x2) * 4
                return (0..<3).map { c in
                    median3(Double(buffer[i0 + c]), Double(buffer[i1 + c]), Double(buffer[i2 + c]))
                }
            }
            var foreground = 0, colorful = 0, vividAccent = 0, brightness = 0.0
            for x in 0..<w {
                let start = sampleMargin(x: x, y: 0)
                let end = sampleMargin(x: x, y: h - 1)
                for y in 0..<h {
                    let i = (y * w + x) * 4, t = Double(y) / Double(h - 1)
                    let rgb = (0..<3).map { Double(buffer[i + $0]) }
                    let background = (0..<3).map { start[$0] * (1 - t) + end[$0] * t }
                    let contrast = (0..<3).map { abs(rgb[$0] - background[$0]) }.max() ?? 0
                    let alpha = min(1, max(0, (contrast - 10) / 40))
                    if alpha > 0.6 {
                        foreground += 1
                        brightness += (rgb[0] + rgb[1] + rgb[2]) / 3
                        // Anti-aliasing mixes white glyph edges with colorful wallpaper.
                        // Test that mixture, rather than treating its tinted edges as a colored icon.
                        let residual = [0.0, 255.0].map { target -> Double in
                            let direction = background.map { target - $0 }
                            let delta = zip(rgb, background).map { $0 - $1 }
                            let length = direction.reduce(0) { $0 + $1 * $1 }
                            let fraction = min(1, max(0, zip(delta, direction).reduce(0) { $0 + $1.0 * $1.1 } / max(1, length)))
                            return zip(delta, direction).map { abs($0 - fraction * $1) }.max() ?? 0
                        }.min() ?? 255
                        if residual > 18 { colorful += 1 }
                        let chroma = (rgb.max() ?? 0) - (rgb.min() ?? 0)
                        if alpha > 0.75 && residual > 40 && chroma > 70 { vividAccent += 1 }
                    }
                    for c in 0..<3 { buffer[i + c] = UInt8(min(255, max(0, rgb[c] * alpha))) }
                    buffer[i + 3] = UInt8(alpha * 255)
                }
            }
            guard foreground > 3 else { return nil }
            let template = Double(colorful) / Double(foreground) < 0.12 && vividAccent < 6
            if template {
                for i in stride(from: 0, to: buffer.count, by: 4) {
                    buffer[i] = buffer[i + 3]; buffer[i + 1] = buffer[i + 3]; buffer[i + 2] = buffer[i + 3]
                }
            }
            guard let output = context.makeImage() else { return nil }
            let icon = NSImage(cgImage: output, size: points); icon.isTemplate = template
            return MenuBarImage(image: icon, dark: brightness / Double(foreground) > 127, width: points.width)
        }
    }
}
